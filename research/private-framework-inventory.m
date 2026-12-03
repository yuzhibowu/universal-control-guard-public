// Read-only runtime inventory of Apple's installed framework. No client
// instantiation, XPC calls, preference writes, or private method invocation.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

int main(void) {
    @autoreleasepool {
        const char *path = "/System/Library/PrivateFrameworks/UniversalControl.framework/Versions/A/UniversalControl";
        void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
        if (!handle) { fprintf(stderr, "%s\n", dlerror()); return 1; }
        unsigned count = 0;
        const char **names = objc_copyClassNamesForImage(path, &count);
        printf("Image classes: %u\n", count);
        for (unsigned i = 0; i < count; i++) {
            Class cls = objc_getClass(names[i]);
            printf("\nCLASS %s\n", names[i]);
            for (int meta = 0; meta < 2; meta++) {
                unsigned n = 0;
                Method *methods = class_copyMethodList(meta ? object_getClass(cls) : cls, &n);
                for (unsigned j = 0; j < n; j++) {
                    printf("%c %s %s\n", meta ? '+' : '-', sel_getName(method_getName(methods[j])), method_getTypeEncoding(methods[j]));
                }
                free(methods);
            }
            unsigned n = 0;
            Protocol * __unsafe_unretained *protocols = class_copyProtocolList(cls, &n);
            for (unsigned j = 0; j < n; j++) printf("PROTOCOL %s\n", protocol_getName(protocols[j]));
            free(protocols);
        }
        free(names);
        unsigned n = 0;
        Protocol * __unsafe_unretained *protocols = objc_copyProtocolList(&n);
        // This optional runtime SPI only reads protocol metadata. It can reveal
        // block reply types absent from the plain Objective-C type encoding.
        typedef const char *(*ExtendedTypeReader)(Protocol *, SEL, BOOL, BOOL);
        ExtendedTypeReader extended = (ExtendedTypeReader)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
        for (unsigned i = 0; i < n; i++) {
            const char *name = protocol_getName(protocols[i]);
            if (!strstr(name, "UniversalControl")) continue;
            printf("\nPROTOCOL-DEFINITION %s\n", name);
            for (int required = 0; required < 2; required++) {
                unsigned m = 0;
                struct objc_method_description *methods = protocol_copyMethodDescriptionList(protocols[i], required, YES, &m);
                for (unsigned j = 0; j < m; j++) {
                    printf("%s %s\n", sel_getName(methods[j].name), methods[j].types);
                    if (extended) {
                        const char *types = extended(protocols[i], methods[j].name, required, YES);
                        if (types) printf("EXTENDED %s\n", types);
                    }
                }
                free(methods);
            }
        }
        free(protocols);
    }
    return 0;
}
