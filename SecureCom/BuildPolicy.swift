// Compile-time only. Require the app target's configuration even when a
// caller replaces OTHER_SWIFT_FLAGS or adds Swift compilation conditions.
#if SC_CONFIG_Debug && !SC_CONFIG_Release
    #if !DEBUG || !SC_MODE_developer || SC_MODE_standard || SC_MODE_instrumented || SC_MODE_optimizedDeveloper || SC_CAPTURE || SC_DEVELOPER_UI
        #error("SecureCom Debug requires the developer build without experimental flags")
    #endif
#elseif SC_CONFIG_Release && !SC_CONFIG_Debug
    #if DEBUG || SC_MODE_developer
        #error("SecureCom Release cannot enable Debug")
    #elseif SC_MODE_standard
        #if SC_CAPTURE || SC_DEVELOPER_UI || SC_MODE_instrumented || SC_MODE_optimizedDeveloper
            #error("SecureCom Standard Release cannot include capture or developer tools")
        #endif
    #elseif SC_MODE_instrumented || SC_MODE_optimizedDeveloper
        #if !targetEnvironment(simulator) || !SC_CAPTURE
            #error("SecureCom experimental Release builds require simulator capture")
        #endif
        #if SC_MODE_instrumented && (SC_MODE_optimizedDeveloper || SC_DEVELOPER_UI)
            #error("SecureCom instrumented Release requires the Release interface")
        #elseif SC_MODE_optimizedDeveloper && !SC_DEVELOPER_UI
            #error("SecureCom optimized developer build requires developer tools")
        #endif
    #else
        #error("Unknown SecureCom Release variant")
    #endif
#else
    #error("Missing or conflicting SecureCom build configuration")
#endif
