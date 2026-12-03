import DynamicFonts
import DynamicRuntime
import LinuxHost
import RuntimeFonts
import RuntimeHost

/// The Fonts contract (`Documentation/Contracts/Fonts.md` in AppRuntime):
/// AppRuntime's `HostFontFace` over `FreeTypeFontEngine`, with the fonts in
/// the app's bundle added to Fontconfig's. Main loop only.
public enum LinuxFonts: HostModule {

    public static var contracts: [ContractDescriptor] {
        HostFontsModule.contracts
    }

    public static func register(in registrar: some ContractRegistrar) {
        if HostFontFace.engine == nil {
            HostFontFace.engine = FreeTypeFontEngine()
            if HostFontFace.engine == nil {
                HostLog.error("fonts: FreeType or Fontconfig didn't start: there are no fonts")
            }
        }
        HostFontsModule.register(in: registrar)
    }
}
