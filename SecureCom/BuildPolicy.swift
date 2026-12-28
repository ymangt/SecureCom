// Compile-time only. Require the app target's configuration even when a
// caller replaces OTHER_SWIFT_FLAGS or adds Swift compilation conditions.
#if SC_MODE_optimizedDeveloper || SC_DEVELOPER_UI
    #error("SecureCom Optimized Developer and SC_DEVELOPER_UI are retired")
#elseif SC_CONFIG_Debug && !SC_CONFIG_Release
    #if !DEBUG || !SC_MODE_developer || SC_MODE_standard || SC_MODE_instrumented || SC_CAPTURE
        #error("SecureCom Debug requires the developer build without experimental flags")
    #endif
#elseif SC_CONFIG_Release && !SC_CONFIG_Debug
    #if DEBUG || SC_MODE_developer
        #error("SecureCom Release cannot enable Debug")
    #elseif SC_MODE_standard
        #if SC_CAPTURE || SC_MODE_instrumented
            #error("SecureCom Standard Release cannot include capture or developer tools")
        #endif
    #elseif SC_MODE_instrumented
        #if !targetEnvironment(simulator) || !SC_CAPTURE
            #error("SecureCom instrumented Release requires simulator capture")
        #endif
    #else
        #error("Unknown SecureCom Release variant")
    #endif
#else
    #error("Missing or conflicting SecureCom build configuration")
#endif
