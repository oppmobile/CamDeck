#include "CUVC.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define UVC_INTERFACE_CLASS_VIDEO 14
#define UVC_SUBCLASS_VIDEOCONTROL 1
#define USB_DESC_INTERFACE 0x04
#define UVC_CS_INTERFACE 0x24
#define UVC_VC_HEADER 0x01
#define UVC_VC_INPUT_TERMINAL 0x02
#define UVC_VC_PROCESSING_UNIT 0x05
#define UVC_VC_EXTENSION_UNIT 0x06
#define UVC_VC_ENCODING_UNIT 0x07
#define UVC_ITT_CAMERA 0x0201

struct CUVCDevice {
    io_service_t service;
    IOUSBInterfaceInterface220 **interface;
    pthread_mutex_t lock;
    CUVCDeviceInfo info;
};

// MARK: - Registry helpers

static CFTypeRef copyProperty(io_service_t service, CFStringRef key, bool searchParents) {
    IOOptionBits options = searchParents ? (kIORegistryIterateRecursively | kIORegistryIterateParents) : 0;
    return IORegistryEntrySearchCFProperty(service, kIOServicePlane, key, kCFAllocatorDefault, options);
}

static bool readNumber(io_service_t service, CFStringRef key, bool searchParents, int64_t *out) {
    CFTypeRef value = copyProperty(service, key, searchParents);
    if (!value) return false;
    bool ok = CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, out);
    CFRelease(value);
    return ok;
}

static void readString(io_service_t service, CFStringRef key, CFStringRef fallbackKey, char *buffer, size_t size) {
    CFTypeRef value = copyProperty(service, key, true);
    if (!value && fallbackKey) value = copyProperty(service, fallbackKey, true);
    if (!value) return;
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)value, buffer, (CFIndex)size, kCFStringEncodingUTF8);
    }
    CFRelease(value);
}

// MARK: - Descriptor parsing

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }

static uint32_t bitmap(const uint8_t *p, uint8_t size) {
    uint32_t value = 0;
    for (uint8_t i = 0; i < size && i < 4; i++) value |= (uint32_t)p[i] << (8 * i);
    return value;
}

static void parseVideoControlDescriptor(const uint8_t *d, CUVCDeviceInfo *info) {
    uint8_t length = d[0];
    if (length < 3 || d[1] != UVC_CS_INTERFACE) return;

    switch (d[2]) {
    case UVC_VC_HEADER:
        if (length >= 5) info->bcdUVC = le16(d + 3);
        break;

    case UVC_VC_INPUT_TERMINAL:
        if (length >= 8 && le16(d + 4) == UVC_ITT_CAMERA && info->cameraTerminalID == 0) {
            info->cameraTerminalID = d[3];
            if (length >= 15) {
                info->objectiveFocalLengthMin = le16(d + 8);
                info->objectiveFocalLengthMax = le16(d + 10);
                info->ocularFocalLength = le16(d + 12);
                uint8_t size = d[14];
                if (length >= 15 + size) info->cameraControls = bitmap(d + 15, size);
            }
        }
        break;

    case UVC_VC_PROCESSING_UNIT:
        if (length >= 8 && info->processingUnitID == 0) {
            info->processingUnitID = d[3];
            info->maxMultiplier = le16(d + 5);
            uint8_t size = d[7];
            if (length >= 8 + size) info->processingControls = bitmap(d + 8, size);
        }
        break;

    case UVC_VC_EXTENSION_UNIT:
        if (length >= 24 && info->extensionUnitCount < CUVC_MAX_EXTENSION_UNITS) {
            CUVCExtensionUnit *unit = &info->extensionUnits[info->extensionUnitCount++];
            unit->unitID = d[3];
            memcpy(unit->guid, d + 4, 16);
            unit->numControls = d[20];
            uint8_t pins = d[21];
            if (length >= 23 + pins) {
                uint8_t size = d[22 + pins];
                unit->controlSize = size;
                for (uint8_t i = 0; i < size && i < sizeof(unit->controls) && 23 + pins + i < length; i++) {
                    unit->controls[i] = d[23 + pins + i];
                }
            }
        }
        break;

    case UVC_VC_ENCODING_UNIT:
        if (length >= 4 && info->encodingUnitID == 0) info->encodingUnitID = d[3];
        break;
    }
}

static bool hasTopology(const CUVCDeviceInfo *info) {
    return info->cameraTerminalID != 0 || info->processingUnitID != 0;
}

/// Preferred path: walk the class-specific descriptors that follow the VideoControl interface descriptor.
static void readInterfaceDescriptors(CUVCDevice *device) {
    const IOUSBDescriptorHeader *descriptor = NULL;
    while ((descriptor = (*device->interface)->FindNextAssociatedDescriptor(device->interface, descriptor, kUSBAnyDesc)) != NULL) {
        if (descriptor->bDescriptorType == UVC_CS_INTERFACE) {
            parseVideoControlDescriptor((const uint8_t *)descriptor, &device->info);
        }
    }
    if (hasTopology(&device->info)) device->info.descriptorSource = 1;
}

/// Fallback path: read the whole configuration descriptor from the parent USB device.
static void readConfigurationDescriptor(CUVCDevice *device) {
    io_service_t parent = IO_OBJECT_NULL;
    if (IORegistryEntryGetParentEntry(device->service, kIOServicePlane, &parent) != KERN_SUCCESS) return;

    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(parent, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(parent);
    if (kr != KERN_SUCCESS || !plugin) return;

    IOUSBDeviceInterface **usbDevice = NULL;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&usbDevice);
    IODestroyPlugInInterface(plugin);
    if (!usbDevice) return;

    UInt8 configCount = 0, currentConfig = 0;
    (*usbDevice)->GetNumberOfConfigurations(usbDevice, &configCount);
    (*usbDevice)->GetConfiguration(usbDevice, &currentConfig);

    IOUSBConfigurationDescriptorPtr config = NULL;
    for (UInt8 index = 0; index < (configCount ? configCount : 1); index++) {
        IOUSBConfigurationDescriptorPtr candidate = NULL;
        if ((*usbDevice)->GetConfigurationDescriptorPtr(usbDevice, index, &candidate) != kIOReturnSuccess || !candidate) continue;
        if (!config || candidate->bConfigurationValue == currentConfig) config = candidate;
    }

    if (config) {
        const uint8_t *bytes = (const uint8_t *)config;
        uint16_t total = USBToHostWord(config->wTotalLength);
        bool inVideoControl = false;
        for (uint16_t offset = 0; offset + 2 <= total;) {
            uint8_t length = bytes[offset];
            if (length < 2 || offset + length > total) break;
            uint8_t type = bytes[offset + 1];
            if (type == USB_DESC_INTERFACE && length >= 9) {
                inVideoControl = bytes[offset + 2] == device->info.interfaceNumber &&
                                 bytes[offset + 5] == UVC_INTERFACE_CLASS_VIDEO &&
                                 bytes[offset + 6] == UVC_SUBCLASS_VIDEOCONTROL;
            } else if (inVideoControl && type == UVC_CS_INTERFACE) {
                parseVideoControlDescriptor(bytes + offset, &device->info);
            }
            offset += length;
        }
        if (hasTopology(&device->info)) device->info.descriptorSource = 2;
    }

    (*usbDevice)->Release(usbDevice);
}

// MARK: - Device lifecycle

static CUVCDevice *openDevice(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (kr != KERN_SUCCESS || !plugin) {
        IOObjectRelease(service);
        return NULL;
    }

    IOUSBInterfaceInterface220 **interface = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID220), (LPVOID *)&interface);
    IODestroyPlugInInterface(plugin);
    if (result != S_OK || !interface) {
        IOObjectRelease(service);
        return NULL;
    }

    CUVCDevice *device = calloc(1, sizeof(CUVCDevice));
    device->service = service;
    device->interface = interface;
    pthread_mutex_init(&device->lock, NULL);

    CUVCDeviceInfo *info = &device->info;
    int64_t number = 0;
    if (readNumber(service, CFSTR("bInterfaceNumber"), false, &number)) info->interfaceNumber = (uint8_t)number;
    else {
        UInt8 interfaceNumber = 0;
        (*interface)->GetInterfaceNumber(interface, &interfaceNumber);
        info->interfaceNumber = interfaceNumber;
    }
    if (readNumber(service, CFSTR("idVendor"), true, &number)) info->vendorID = (uint16_t)number;
    if (readNumber(service, CFSTR("idProduct"), true, &number)) info->productID = (uint16_t)number;
    if (readNumber(service, CFSTR("bcdDevice"), true, &number)) info->bcdDevice = (uint16_t)number;
    if (readNumber(service, CFSTR("locationID"), true, &number)) info->locationID = (uint32_t)number;
    readString(service, CFSTR("kUSBProductString"), CFSTR("USB Product Name"), info->productName, sizeof(info->productName));
    readString(service, CFSTR("kUSBVendorString"), CFSTR("USB Vendor Name"), info->vendorName, sizeof(info->vendorName));
    readString(service, CFSTR("kUSBSerialNumberString"), CFSTR("USB Serial Number"), info->serialNumber, sizeof(info->serialNumber));

    readInterfaceDescriptors(device);
    if (!hasTopology(info)) {
        // Start over so a partial parse from the first pass can't mix with the second.
        info->bcdUVC = 0;
        info->extensionUnitCount = 0;
        readConfigurationDescriptor(device);
    }
    return device;
}

size_t CUVCCopyDevices(CUVCDevice ***outDevices) {
    *outDevices = NULL;
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBHostInterfaceClassName);
    if (!matching) return 0;

    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) return 0;

    CUVCDevice **list = NULL;
    size_t count = 0, capacity = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        int64_t interfaceClass = -1, interfaceSubClass = -1;
        bool isVideoControl = readNumber(service, CFSTR("bInterfaceClass"), false, &interfaceClass) &&
                              readNumber(service, CFSTR("bInterfaceSubClass"), false, &interfaceSubClass) &&
                              interfaceClass == UVC_INTERFACE_CLASS_VIDEO && interfaceSubClass == UVC_SUBCLASS_VIDEOCONTROL;
        if (!isVideoControl) {
            IOObjectRelease(service);
            continue;
        }

        CUVCDevice *device = openDevice(service);
        if (!device) continue;
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 4;
            list = realloc(list, capacity * sizeof(CUVCDevice *));
        }
        list[count++] = device;
    }
    IOObjectRelease(iterator);

    *outDevices = list;
    return count;
}

const CUVCDeviceInfo *CUVCDeviceGetInfo(const CUVCDevice *device) {
    return device ? &device->info : NULL;
}

int32_t CUVCDeviceRequest(CUVCDevice *device, uint8_t request, uint8_t unitID, uint8_t selector,
                          void *data, uint16_t length, uint16_t *bytesTransferred) {
    if (bytesTransferred) *bytesTransferred = 0;
    if (!device || !device->interface) return kIOReturnNotOpen;

    bool isSet = (request & 0x80) == 0;
    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = USBmakebmRequestType(isSet ? kUSBOut : kUSBIn, kUSBClass, kUSBInterface);
    req.bRequest = request;
    req.wValue = (UInt16)(selector << 8);
    req.wIndex = (UInt16)((unitID << 8) | device->info.interfaceNumber);
    req.wLength = length;
    req.pData = data;
    req.noDataTimeout = 1000;
    req.completionTimeout = 2000;

    pthread_mutex_lock(&device->lock);
    IOReturn result = (*device->interface)->ControlRequestTO(device->interface, 0, &req);
    pthread_mutex_unlock(&device->lock);

    if (bytesTransferred) *bytesTransferred = (uint16_t)req.wLenDone;
    return result;
}

void CUVCDeviceClose(CUVCDevice *device) {
    if (!device) return;
    if (device->interface) (*device->interface)->Release(device->interface);
    if (device->service) IOObjectRelease(device->service);
    pthread_mutex_destroy(&device->lock);
    free(device);
}

const char *CUVCErrorString(int32_t error) {
    switch (error) {
    case kIOReturnSuccess: return "success";
    case kIOUSBPipeStalled: return "the camera rejected the request (pipe stalled)";
    case kIOUSBTransactionTimeout: return "the camera did not respond in time";
    case kIOReturnNoDevice: return "the camera was disconnected";
    case kIOReturnNotOpen: return "the camera is not open";
    case kIOReturnNotResponding: return "the camera is not responding";
    case kIOReturnExclusiveAccess: return "another process has exclusive access to the camera";
    case kIOReturnNotPermitted: return "the system did not permit the request";
    default: return mach_error_string(error);
    }
}
