// Windows GDB interprets redirections and uses the ANSI code page at launch.
// Restore escaped UTF-16 units (Windows) or UTF-8 bytes (POSIX) before V initializes os.args.
#ifdef _WIN32
{
    char mode[2];
    if (GetEnvironmentVariableA("VDAP_ESCAPED_ARGS", mode, 2) == 1 && mode[0] == '1') {
        SetEnvironmentVariableA("VDAP_ESCAPED_ARGS", NULL);
        for (int i = 1; i < argc; i++) {
            wchar_t *src = argv[i], *dst = argv[i];
            while (*src) {
                if (*src != '~') {
                    *dst++ = *src++;
                    continue;
                }
                unsigned unit = 0;
                for (int j = 1; j <= 4; j++) {
                    wchar_t c = src[j];
                    if (c >= '0' && c <= '9') unit = unit * 16 + c - '0';
                    else if (c >= 'a' && c <= 'f') unit = unit * 16 + c - 'a' + 10;
                    else return 1;
                }
                *dst++ = (wchar_t)unit;
                src += 5;
            }
            *dst = 0;
        }
    }
}
#else
{
    extern int unsetenv(char *);
    const char *mode = getenv("VDAP_ESCAPED_ARGS");
    if (mode && mode[0] == '1' && mode[1] == 0) {
        char key[] = "VDAP_ESCAPED_ARGS";
        unsetenv(key);
        for (int i = 1; i < argc; i++) {
            char *src = argv[i], *dst = argv[i];
            while (*src) {
                if (*src != '~') {
                    *dst++ = *src++;
                    continue;
                }
                unsigned byte = 0;
                for (int j = 1; j <= 2; j++) {
                    unsigned char c = (unsigned char)src[j];
                    if (c >= '0' && c <= '9') byte = byte * 16 + c - '0';
                    else if (c >= 'a' && c <= 'f') byte = byte * 16 + c - 'a' + 10;
                    else return 1;
                }
                *dst++ = (char)byte;
                src += 3;
            }
            *dst = 0;
        }
    }
}
#endif
