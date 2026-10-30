/* Run in the guest against the normally installed CoreText framework.
 * Inputs: DejaVuSans.ttf, fonttools TestTTC.ttc, corrupt file, missing path.
 * TestTTC provenance: fonttools 21b4060825fdb1259cf205208c49595b7cd670ec,
 * Tests/ttx/data/TestTTC.ttc (MIT); two real faces, both TestTTF-Regular.
 * No font binaries are redistributed by this fixture.
 */
#include <CoreText/CoreText.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

static CFURLRef fileURL(const char *path)
{
    return CFURLCreateFromFileSystemRepresentation(NULL,
        (const UInt8 *)path, strlen(path), false);
}

static void checkString(CTFontDescriptorRef descriptor, CFStringRef key,
                        CFStringRef expected)
{
    CFTypeRef value = CTFontDescriptorCopyAttribute(descriptor, key);
    assert(value && CFGetTypeID(value) == CFStringGetTypeID());
    assert(CFEqual(value, expected));
    CFRelease(value);
}

static void checkFont(const char *path, CFIndex count, CFStringRef name,
                      CFStringRef family, CFStringRef style)
{
    CFURLRef url = fileURL(path);
    CFArrayRef fonts = CTFontManagerCreateFontDescriptorsFromURL(url);
    assert(fonts && CFArrayGetCount(fonts) == count);
    for (CFIndex i = 0; i < count; ++i) {
        CTFontDescriptorRef descriptor = (CTFontDescriptorRef)
            CFArrayGetValueAtIndex(fonts, i);
        assert(CFGetTypeID(descriptor) == CTFontDescriptorGetTypeID());
        assert(CFGetTypeID(descriptor) != CFDictionaryGetTypeID());
        checkString(descriptor, kCTFontNameAttribute, name);
        checkString(descriptor, kCTFontFamilyNameAttribute, family);
        checkString(descriptor, kCTFontStyleNameAttribute, style);
        CFTypeRef fontURL = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute);
        assert(fontURL && CFGetTypeID(fontURL) == CFURLGetTypeID());
        assert(CFEqual(fontURL, url));
        CFRelease(fontURL);
        CFNumberRef index = CTFontDescriptorCopyAttribute(descriptor,
            CFSTR("NSCTFontIndexAttribute"));
        long actual = -1;
        assert(index && CFGetTypeID(index) == CFNumberGetTypeID());
        assert(CFNumberGetValue(index, kCFNumberLongType, &actual));
        assert(actual == i);
        CFRelease(index);
        CFDictionaryRef attributes = CTFontDescriptorCopyAttributes(descriptor);
        CTFontDescriptorRef copy = CTFontDescriptorCreateWithAttributes(attributes);
        CFRelease(attributes);
        assert(copy && CFEqual(copy, descriptor));
        assert(CFHash(copy) == CFHash(descriptor));
        CFRelease(copy);
    }
    CTFontDescriptorRef survivor = (CTFontDescriptorRef)CFRetain(
        CFArrayGetValueAtIndex(fonts, count - 1));
    CFTypeRef savedName = CTFontDescriptorCopyAttribute(survivor, kCTFontNameAttribute);
    CFRelease(fonts);
    checkString(survivor, kCTFontFamilyNameAttribute, family);
    CFRelease(survivor);
    assert(CFEqual(savedName, name));
    CFRelease(savedName);
    CFRelease(url);
}

int main(int argc, char **argv)
{
    assert(argc == 5);
    checkFont(argv[1], 1, CFSTR("DejaVuSans"), CFSTR("DejaVu Sans"), CFSTR("Book"));
    checkFont(argv[2], 2, CFSTR("TestTTF-Regular"), CFSTR("Test TTF"), CFSTR("Regular"));
    for (int i = 3; i <= 4; ++i) {
        CFURLRef url = fileURL(argv[i]);
        assert(!CTFontManagerCreateFontDescriptorsFromURL(url));
        CFRelease(url);
    }
    CFURLRef remote = CFURLCreateWithString(NULL, CFSTR("https://example.invalid/font.ttf"), NULL);
    assert(!CTFontManagerCreateFontDescriptorsFromURL(remote));
    CFRelease(remote);
    CFMutableDictionaryRef attributes = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(attributes, kCTFontNameAttribute, CFSTR("Original"));
    CTFontDescriptorRef descriptor = CTFontDescriptorCreateWithAttributes(attributes);
    CFDictionarySetValue(attributes, kCTFontNameAttribute, CFSTR("Changed"));
    CFRelease(attributes);
    checkString(descriptor, kCTFontNameAttribute, CFSTR("Original"));
    assert(!CTFontDescriptorCopyAttribute(descriptor, CFSTR("absent")));
    CFRelease(descriptor);
    puts("PASS: font names, family/style, all collection faces, URL/index, CF type and ownership, invalid inputs");
    return 0;
}
