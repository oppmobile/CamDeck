// A placeholder app with CamDeck's bundle identifier. scripts/build-app.sh builds it only so
// Xcode's automatic signing produces the provisioning profile that lets CamDeck install
// system extensions, plus a signed copy of the camera extension. The real app comes from
// Swift Package Manager and is re-signed with that profile.
@main
enum SigningHost {
    static func main() {}
}
