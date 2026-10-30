#import <CoreText/CTFontDescriptor.h>

#include <CoreFoundation/CFRuntime.h>
#include <CoreFoundation/CFDictionary.h>
#include <pthread.h>

const CFStringRef kCTFontURLAttribute = CFSTR("NSCTFontFileURLAttribute");
const CFStringRef kCTFontNameAttribute = CFSTR("NSFontNameAttribute");
const CFStringRef kCTFontDisplayNameAttribute = CFSTR("NSFontVisibleNameAttribute");
const CFStringRef kCTFontFamilyNameAttribute = CFSTR("NSFontFamilyAttribute");
const CFStringRef kCTFontStyleNameAttribute = CFSTR("NSFontFaceAttribute");
const CFStringRef kCTFontTraitsAttribute = CFSTR("NSCTFontTraitsAttribute");
const CFStringRef kCTFontVariationAttribute = CFSTR("NSCTFontVariationAttribute");
const CFStringRef kCTFontSizeAttribute = CFSTR("NSFontSizeAttribute");
const CFStringRef kCTFontMatrixAttribute = CFSTR("NSCTFontMatrixAttribute");
const CFStringRef kCTFontCascadeListAttribute = CFSTR("NSCTFontCascadeListAttribute");
const CFStringRef kCTFontCharacterSetAttribute = CFSTR("NSCTFontCharacterSetAttribute");
const CFStringRef kCTFontLanguagesAttribute = CFSTR("NSCTFontLanguagesAttribute");
const CFStringRef kCTFontBaselineAdjustAttribute = CFSTR("NSCTFontBaselineAdjustAttribute");
const CFStringRef kCTFontMacintoshEncodingsAttribute = CFSTR("NSCTFontMacintoshEncodingsAttribute");
const CFStringRef kCTFontFeaturesAttribute = CFSTR("NSCTFontFeaturesAttribute");
const CFStringRef kCTFontFeatureSettingsAttribute = CFSTR("NSCTFontFeatureSettingsAttribute");
const CFStringRef kCTFontFixedAdvanceAttribute = CFSTR("NSCTFontFixedAdvanceAttribute");
const CFStringRef kCTFontOrientationAttribute = CFSTR("NSCTFontOrientationAttribute");
const CFStringRef kCTFontEnabledAttribute = CFSTR("NSCTFontEnabledAttribute");
const CFStringRef kCTFontFormatAttribute = CFSTR("NSCTFontFormatAttribute");
const CFStringRef kCTFontRegistrationScopeAttribute = CFSTR("NSCTFontRegistrationScopeAttribute");
const CFStringRef kCTFontPriorityAttribute = CFSTR("NSCTFontPriorityAttribute");

/* The vendored and darling-cocotron upstream d89d7aa implementations contain
 * only a stub; the read-only vibedarling checkout has no Cocotron provider.
 * Use the existing CoreFoundation runtime, not a dictionary masquerading as a
 * descriptor. Attributes are an immutable snapshot owned by this CF object. */
struct __CTFontDescriptor {
    CFRuntimeBase base;
    CFDictionaryRef attributes;
};

static CFTypeID descriptorType;
static pthread_once_t descriptorOnce = PTHREAD_ONCE_INIT;

static void descriptorFinalize(CFTypeRef object)
{
    CFDictionaryRef attributes = ((CTFontDescriptorRef)object)->attributes;
    if (attributes)
        CFRelease(attributes);
}

static Boolean descriptorEqual(CFTypeRef a, CFTypeRef b)
{
    return CFEqual(((CTFontDescriptorRef)a)->attributes,
                   ((CTFontDescriptorRef)b)->attributes);
}

static CFHashCode descriptorHash(CFTypeRef object)
{
    return CFHash(((CTFontDescriptorRef)object)->attributes);
}

static void descriptorRegister(void)
{
    static const CFRuntimeClass descriptorClass = {
        .className = "CTFontDescriptor",
        .finalize = descriptorFinalize,
        .equal = descriptorEqual,
        .hash = descriptorHash,
    };
    descriptorType = _CFRuntimeRegisterClass(&descriptorClass);
}

CFTypeID CTFontDescriptorGetTypeID(void)
{
    pthread_once(&descriptorOnce, descriptorRegister);
    return descriptorType;
}

CTFontDescriptorRef CTFontDescriptorCreateWithAttributes(CFDictionaryRef attributes)
{
    if (!attributes || CFGetTypeID(attributes) != CFDictionaryGetTypeID())
        return NULL;
    CTFontDescriptorRef descriptor = (CTFontDescriptorRef)_CFRuntimeCreateInstance(
        kCFAllocatorDefault, CTFontDescriptorGetTypeID(),
        sizeof(struct __CTFontDescriptor) - sizeof(CFRuntimeBase), NULL);
    if (!descriptor)
        return NULL;
    descriptor->attributes = CFDictionaryCreateCopy(kCFAllocatorDefault, attributes);
    if (!descriptor->attributes) {
        CFRelease(descriptor);
        return NULL;
    }
    return descriptor;
}

CFDictionaryRef CTFontDescriptorCopyAttributes(CTFontDescriptorRef descriptor)
{
    return CFDictionaryCreateCopy(kCFAllocatorDefault, descriptor->attributes);
}

CFTypeRef CTFontDescriptorCopyAttribute(CTFontDescriptorRef descriptor, CFStringRef attribute)
{
    CFTypeRef value = CFDictionaryGetValue(descriptor->attributes, attribute);
    return value ? CFRetain(value) : NULL;
}
