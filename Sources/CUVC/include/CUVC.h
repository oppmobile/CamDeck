// CUVC — a tiny, vendor-agnostic USB Video Class (UVC) control layer for macOS.
//
// It talks to the VideoControl interface of any UVC webcam through IOKit's
// default control pipe, without claiming the device, so the system camera
// driver (and every app using the camera) keeps working while controls change.

#ifndef CUVC_H
#define CUVC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CUVC_MAX_EXTENSION_UNITS 16
#define CUVC_STRING_LENGTH 128

/// UVC class-specific request codes (UVC 1.5, table A-8).
enum {
    CUVC_SET_CUR = 0x01,
    CUVC_GET_CUR = 0x81,
    CUVC_GET_MIN = 0x82,
    CUVC_GET_MAX = 0x83,
    CUVC_GET_RES = 0x84,
    CUVC_GET_LEN = 0x85,
    CUVC_GET_INFO = 0x86,
    CUVC_GET_DEF = 0x87,
};

typedef struct {
    uint8_t unitID;
    uint8_t guid[16];      // raw descriptor bytes (little-endian GUID layout)
    uint8_t numControls;
    uint8_t controlSize;
    uint8_t controls[8];   // first bytes of bmControls
} CUVCExtensionUnit;

typedef struct {
    uint32_t locationID;
    uint16_t vendorID;
    uint16_t productID;
    uint16_t bcdDevice;
    uint16_t bcdUVC;
    uint8_t interfaceNumber;
    uint8_t cameraTerminalID;      // 0 when the camera has no camera terminal
    uint8_t processingUnitID;      // 0 when the camera has no processing unit
    uint8_t encodingUnitID;
    uint32_t cameraControls;       // bmControls of the camera terminal
    uint32_t processingControls;   // bmControls of the processing unit
    uint16_t objectiveFocalLengthMin;
    uint16_t objectiveFocalLengthMax;
    uint16_t ocularFocalLength;
    uint16_t maxMultiplier;
    uint8_t descriptorSource;      // 1 = interface descriptors, 2 = configuration descriptor
    uint8_t extensionUnitCount;
    CUVCExtensionUnit extensionUnits[CUVC_MAX_EXTENSION_UNITS];
    char productName[CUVC_STRING_LENGTH];
    char vendorName[CUVC_STRING_LENGTH];
    char serialNumber[CUVC_STRING_LENGTH];
} CUVCDeviceInfo;

typedef struct CUVCDevice CUVCDevice;

/// Finds every USB Video Class control interface on the system.
/// Returns the number of devices; *outDevices receives a malloc'd array that the
/// caller releases with free(). Each device must be closed with CUVCDeviceClose.
size_t CUVCCopyDevices(CUVCDevice ***outDevices);

const CUVCDeviceInfo *CUVCDeviceGetInfo(const CUVCDevice *device);

/// Sends a class-specific request to a terminal or unit on the VideoControl interface.
/// Returns an IOReturn: 0 on success.
int32_t CUVCDeviceRequest(CUVCDevice *device, uint8_t request, uint8_t unitID, uint8_t selector,
                          void *data, uint16_t length, uint16_t *bytesTransferred);

void CUVCDeviceClose(CUVCDevice *device);

/// Human-readable text for an IOReturn produced by CUVCDeviceRequest.
const char *CUVCErrorString(int32_t error);

#ifdef __cplusplus
}
#endif

#endif
