#import <CoreText/CTFontManager.h>
#include <CoreFoundation/CoreFoundation.h>
#include <ft2build.h>
#include FT_FREETYPE_H

/* Parsing is delegated to the same FreeType provider used by Onyx2D.
 * Vendored/upstream d89d7aa CoreText has no implementation to reuse, and the
 * read-only vibedarling tree contains no Cocotron implementation.
 * Read through guest CF file I/O: FreeType is an ELF wrapper, so FT_New_Face
 * would interpret a guest pathname in the host namespace. Memory faces avoid
 * that mismatch and do not mutate fontconfig's global registration state. */
CFArrayRef CTFontManagerCreateFontDescriptorsFromURL(CFURLRef fileURL)
{
    if (!fileURL || CFGetTypeID(fileURL) != CFURLGetTypeID())
        return NULL;
    CFStringRef scheme = CFURLCopyScheme(fileURL);
    Boolean isFile = scheme && CFStringCompare(scheme, CFSTR("file"),
        kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    if (scheme)
        CFRelease(scheme);
    if (!isFile)
        return NULL;

    CFDataRef data = NULL;
    if (!CFURLCreateDataAndPropertiesFromResource(kCFAllocatorDefault,
            fileURL, &data, NULL, NULL, NULL) || !data)
        return NULL;
    FT_Library library = NULL;
    FT_Face face = NULL;
    CFMutableArrayRef descriptors = NULL;
    if (FT_Init_FreeType(&library))
        goto finish;
    if (FT_New_Memory_Face(library, CFDataGetBytePtr(data),
            CFDataGetLength(data), 0, &face))
        goto finish;
    FT_Long count = face->num_faces;
    if (count <= 0)
        goto finish;
    descriptors = CFArrayCreateMutable(kCFAllocatorDefault, count,
                                      &kCFTypeArrayCallBacks);
    if (!descriptors)
        goto finish;
    for (FT_Long index = 0; index < count; ++index) {
        if (index) {
            FT_Done_Face(face);
            face = NULL;
            if (FT_New_Memory_Face(library, CFDataGetBytePtr(data),
                    CFDataGetLength(data), index, &face))
                goto failed;
        }
        CFMutableDictionaryRef attributes = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if (!attributes)
            goto failed;
        CFDictionarySetValue(attributes, kCTFontURLAttribute, fileURL);
        /* CoreText's collection face discriminator is a private attribute,
         * not a new public kCTFontIndexAttribute API. */
        CFNumberRef number = CFNumberCreate(kCFAllocatorDefault,
                                           kCFNumberLongType, &index);
        if (!number) {
            CFRelease(attributes);
            goto failed;
        }
        CFDictionarySetValue(attributes, CFSTR("NSCTFontIndexAttribute"), number);
        CFRelease(number);
        const char *names[] = { FT_Get_Postscript_Name(face),
                               face->family_name, face->style_name };
        const CFStringRef keys[] = { kCTFontNameAttribute,
            kCTFontFamilyNameAttribute, kCTFontStyleNameAttribute };
        for (unsigned i = 0; i < 3; ++i) {
            /* FreeType may legitimately have no name for non-SFNT fonts.
             * Do not invent one or mislabel a family as a PostScript name. */
            if (!names[i])
                continue;
            CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault,
                                            names[i], kCFStringEncodingUTF8);
            if (!name) {
                CFRelease(attributes);
                goto failed;
            }
            CFDictionarySetValue(attributes, keys[i], name);
            CFRelease(name);
        }
        CTFontDescriptorRef descriptor =
            CTFontDescriptorCreateWithAttributes(attributes);
        CFRelease(attributes);
        if (!descriptor)
            goto failed;
        CFArrayAppendValue(descriptors, descriptor);
        CFRelease(descriptor);
    }
    goto finish;
failed:
    CFRelease(descriptors);
    descriptors = NULL;
finish:
    if (face)
        FT_Done_Face(face);
    if (library)
        FT_Done_FreeType(library);
    CFRelease(data);
    return descriptors;
}

const CFStringRef kCTFontManagerRegisteredFontsChangedNotification = CFSTR("CTFontManagerFontChangedNotification");

bool CTFontManagerRegisterGraphicsFont(CGFontRef font, CFErrorRef* error)
{
    printf("STUB %s\n", __PRETTY_FUNCTION__);
    return nil;
}

bool CTFontManagerUnregisterGraphicsFont(CGFontRef font, CFErrorRef *error)
{
    printf("STUB %s\n", __PRETTY_FUNCTION__);
    return nil;
}

CFArrayRef CTFontManagerCopyAvailableFontFamilyNames(void)
{
    printf("STUB %s\n", __PRETTY_FUNCTION__);
    return nil;
}

bool CTFontManagerRegisterFontsForURL(CFURLRef fontURL, CTFontManagerScope scope, CFErrorRef * error)
{
    printf("STUB %s\n", __PRETTY_FUNCTION__);
    return false;
}
