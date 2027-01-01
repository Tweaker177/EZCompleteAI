//
//  EZPhotoGalleryViewController.m
//  EZCompleteUI
//
//  Dark, polished photo gallery. Reads images from /Documents/EZPhotoGallery.
//  Pinch gesture cycles the grid between 2 – 5 columns.
//  Tap → full-screen detail sheet with action buttons.

#import "EZPhotoGalleryViewController.h"
#import "BRCustomGameCreatorViewController.h"
#import "EZAuthManager.h"
#import "EZCoinStoreViewController.h"
#import "EZEntitlementManager.h"
#import "EZImageSettingsViewController.h"
#import "EZPhotoGalleryAnalysisService.h"
#import "EZImageAttachmentPreparer.h"
#import "EZSupabaseConfig.h"
#import "EZMusicService.h"
#import "EZMusicVideoRenderer.h"
#import "EZMusicLibraryManager.h"
#import "EZMediaPlayerManager.h"
#import "EZFileConvertTools.h"
#import "EZSoundLibraryManager.h"
#import "EZSoundManifestEntry.h"
#import "EZTheme.h"
#import "ViewController+EZKeepAwake.h"
#import "helpers.h"
#import <SafariServices/SafariServices.h>
#import <QuartzCore/QuartzCore.h>
#import <PhotosUI/PhotosUI.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CommonCrypto/CommonDigest.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>

@interface EZGallerySoundPickerViewController : UITableViewController
@property (nonatomic, copy, nullable) void (^onPickSound)(NSURL *soundURL);
@end

// ── Notification names ────────────────────────────────────────────────────────

NSNotificationName const EZAttachImageToChat = @"EZAttachImageToChat";
NSNotificationName const EZEditImageInChat   = @"EZEditImageInChat";

// ── Constants ─────────────────────────────────────────────────────────────────

static NSString *const kGalleryCellID   = @"EZGalleryCell";
static NSString *const kGalleryFolderCellID = @"EZGalleryFolderCell";

// The default folders, filed like stock Photos albums. Membership is a
// smart-album test, not a move: a generated GIF lives in GIFs and
// Generated, and every item stays in All Media / Library.
typedef NS_ENUM(NSInteger, EZGalleryFolder) {
    EZGalleryFolderAll = 0,
    EZGalleryFolderGIFs,
    EZGalleryFolderVideos,
    EZGalleryFolderGenerated,
    EZGalleryFolderAttached,
    EZGalleryFolderEdited,
};
static NSString *const kPhotoGalleryDir = @"EZPhotoGallery";
static NSString *const kLegacyAttachmentsDir = @"EZAttachments";
static CGFloat   const kCellSpacing     = 3.0;
static NSInteger const kMinColumns      = 2;
static NSInteger const kMaxColumns      = 5;
static NSInteger const kDefaultColumns  = 3;
static NSString *const kGalleryImagePromptsKey = @"EZGalleryImagePrompts";
static NSString *const kGalleryDigestCacheDefaultsKey = @"EZPhotoGalleryDigestCacheV1";
static NSUInteger const kMaxImageEditSources = 4;
// Combined raw-byte budget for one edit upload (sources + composite).
// Base64 inflates by 4/3, so 18 MB raw stays under a 25 MB request body.
static NSUInteger const kMaxImageEditPayloadBytes = 18 * 1024 * 1024;

// The gallery is a working surface, not a transient picker.  Keep its sheet at
// the top of the screen and require its explicit close control to dismiss it.
// Detail screens are pushed in the same navigation controller, so this also
// protects a long image prompt from pulling the entire presentation downward.
static void EZPinPhotoNavigationSheet(UINavigationController *navigationController) {
    if (!navigationController) return;
    navigationController.modalInPresentation = YES;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = navigationController.sheetPresentationController;
        if (!sheet) return;
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
        sheet.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
        sheet.prefersGrabberVisible = NO;
    }
}

typedef void (^EZGalleryImageStreamEventBlock)(NSDictionary *event);
typedef void (^EZGalleryImageStreamCompletionBlock)(NSDictionary * _Nullable result,
                                                     NSError * _Nullable error);

// Implemented alongside the chat image flow in ViewController.m. Sharing this
// client keeps gallery edits on the same SSE protocol as chat image generation.
@interface EZImageEventStream : NSObject
- (instancetype)initWithToken:(NSString *)token
                          body:(NSDictionary *)body
                         event:(EZGalleryImageStreamEventBlock)event
                    completion:(EZGalleryImageStreamCompletionBlock)completion;
- (void)start;
- (void)cancel;
@end

// The catalog intentionally stores fit-tags separately from the actual edit
// language.  The manifest can therefore select a prompt based on a photo's
// visual content without putting its private summary into the image prompt.
static NSArray<NSDictionary<NSString *, id> *> *EZGallerySurpriseRecipes(void) {
    static NSArray<NSDictionary<NSString *, id> *> *recipes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        recipes = @[
            @{
                @"title": @"Soft Flash Digital Diary",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"event", @"night" ],
                @"prompt": @"Edit this image as a candid early-2000s digital-camera photo: direct soft flash, slightly overexposed highlights, subtle red-eye-style catchlights, cool nighttime shadows, date-stamp optional, casual imperfect framing, light JPEG texture. Preserve the subject’s identity, pose, clothing, and composition.",
            },
            @{
                @"title": @"Editorial Chrome Bloom",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"product", @"object", @"art", @"architecture" ],
                @"prompt": @"Transform the image into a polished fashion editorial with liquid-chrome accents emerging subtly from the environment, pearlescent highlights, silver reflections, clean studio-grade skin texture, and soft white bloom. Keep the original subject and scene instantly recognizable.",
            },
            @{
                @"title": @"Coquette Heirloom Portrait",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple" ],
                @"prompt": @"Restyle as a romantic coquette-inspired heirloom photograph: ivory lace details, pale pink accents, satin ribbon elements, delicate film grain, soft window light, vintage floral background accents, and dreamy shallow depth of field. Preserve facial identity and original outfit silhouette.",
            },
            @{
                @"title": @"Rainy Neon Convenience Store",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"city", @"street", @"architecture", @"vehicle", @"night" ],
                @"prompt": @"Place the existing scene in a cinematic rainy-night atmosphere with neon convenience-store lighting, wet reflective pavement or surfaces, blue-magenta glow, light mist, and a candid urban-film look. Do not alter the subject’s identity, proportions, or pose.",
            },
            @{
                @"title": @"Museum Label Reality",
                @"primary_tags": @[],
                @"prompt": @"Edit the image as though the entire moment is a contemporary artwork displayed in a pristine museum: subtle gallery lighting, a small elegant wall label describing the image, tasteful framed presentation, and realistic visitors softly blurred in the foreground. Preserve the original image as the featured artwork.",
            },
            @{
                @"title": @"Whimsigoth Moonlit Velvet",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"night" ],
                @"prompt": @"Restyle with whimsical gothic charm: deep plum and midnight-blue palette, moonlit rim lighting, antique silver jewelry accents, velvet textures, celestial motifs, faint candle glow, and rich analog-film grain. Keep the person recognizable and retain the original composition.",
            },
            @{
                @"title": @"Sunday Morning Magazine Scan",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"couple", @"food", @"drink", @"product", @"indoor" ],
                @"prompt": @"Turn this into a high-end Sunday lifestyle magazine scan: warm natural light, soft cream paper texture, refined muted colors, subtle halftone print detail, elegant editorial crop, and a tiny unobtrusive fictional caption line. Preserve all key people and objects.",
            },
            @{
                @"title": @"CCTV Angelcore",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"city", @"street", @"indoor", @"night" ],
                @"prompt": @"Reimagine this as surreal security-camera footage from a softly lit angelic space: wide-angle surveillance perspective, timestamp overlay, faint scan lines, glowing white feathers drifting through the scene, fluorescent haze, and an uncanny but beautiful mood. Keep the subject’s face and pose intact.",
            },
            @{
                @"title": @"Old Money Summer",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"outdoors", @"nature", @"travel" ],
                @"prompt": @"Apply an understated old-money summer aesthetic: sun-faded neutrals, linen and cream tones, elegant country-club editorial lighting, subtle 35mm film grain, restrained contrast, and timeless luxury without visible logos. Preserve the original person, outfit, and setting.",
            },
            @{
                @"title": @"Tiny Planet Memory",
                @"primary_tags": @[ @"nature", @"landscape", @"outdoors", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"travel" ],
                @"prompt": @"Convert the environment into a miniature tiny-planet panorama while keeping the subject naturally positioned at the center: curved horizon, dramatic sky, realistic environmental detail, playful wide-angle distortion, and crisp travel-photography color grading.",
            },
            @{
                @"title": @"Bioluminescent Botanical Takeover",
                @"primary_tags": @[ @"person", @"people", @"pet", @"dog", @"cat", @"nature", @"landscape", @"forest", @"beach", @"water", @"city", @"architecture", @"night" ],
                @"prompt": @"Keep the original scene but add a subtle nighttime bioluminescent botanical takeover: glowing vines, translucent flowers, luminous spores, and turquoise-green ambient light interacting realistically with the subject and surfaces. Make it cinematic, believable, and not overly cluttered.",
            },
            @{
                @"title": @"Indie Sleaze Club Flash",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"event", @"night", @"city", @"indoor" ],
                @"prompt": @"Edit in an indie-sleaze nightlife style: harsh direct flash, dark background falloff, smudged metallic makeup accents, high ISO grain, motion blur at the edges, saturated red and electric-blue lights, and an unpolished candid-party energy. Preserve identity and body proportions.",
            },
            @{
                @"title": @"Cloud Computing Portrait",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"nature", @"landscape", @"sky", @"water" ],
                @"prompt": @"Integrate soft, realistic clouds into the image as physical design elements: cloud shadows, airy mist around the subject, translucent sky reflections, and small floating interface-like shapes made from vapor. Keep the result elegant, photorealistic, and cohesive.",
            },
            @{
                @"title": @"Wes Anderson–Adjacent Storybook Symmetry",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"city", @"architecture", @"street", @"indoor", @"art" ],
                @"prompt": @"Restyle with highly symmetrical storybook cinematography: centered composition, pastel color blocking, meticulous production design, warm vintage color grade, crisp details, and whimsical narrative props. Preserve the original person and make the scene feel intentionally composed.",
            },
            @{
                @"title": @"Hyperpop Sticker Bomb",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"product", @"object", @"art", @"illustration" ],
                @"prompt": @"Apply a hyperpop internet aesthetic: bright candy colors, chrome gradients, translucent UI windows, glitter stars, playful sticker graphics, tiny pixel artifacts, and bold flash lighting. Ensure the original subject remains clear and recognizable beneath the layered design.",
            },
            @{
                @"title": @"Future Archaeology Exhibit",
                @"primary_tags": @[],
                @"prompt": @"Present the image as a recovered artifact in a museum of the future: subtle holographic conservation overlays, catalog number, floating transparent annotations, luminous archival case lighting, and weathered-yet-valuable visual texture. Do not obscure the main subject.",
            },
            @{
                @"title": @"Cottagecore After the Rain",
                @"primary_tags": @[ @"person", @"people", @"pet", @"dog", @"cat", @"nature", @"landscape", @"outdoors", @"forest", @"garden" ],
                @"prompt": @"Create a cottagecore-after-rain mood: lush green foliage, tiny water droplets, soft overcast light, wildflowers, warm knit and wood textures, gentle mist, and a dreamy 35mm-film finish. Maintain the original subject’s identity and pose.",
            },
            @{
                @"title": @"Matchbook Memory",
                @"primary_tags": @[],
                @"prompt": @"Transform this photo into the artwork printed on a vintage matchbook cover: aged paper fibers, slightly faded ink, bold simplified illustration treatment, tasteful typography, tiny match-strike texture, and a nostalgic limited-palette color scheme. Keep the image’s central subject recognizable.",
            },
            @{
                @"title": @"90s Mall Photo Studio",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"baby", @"couple" ],
                @"prompt": @"Edit as a 1990s mall portrait-studio session: painted gradient backdrop, flattering frontal softbox lighting, soft-focus diffusion, visible film texture, coordinated pastel palette, and a slightly awkward charming formal portrait feel. Preserve the person’s real facial features.",
            },
            @{
                @"title": @"Dreamcore Suburban Twilight",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"city", @"architecture", @"street", @"indoor", @"outdoors", @"night" ],
                @"prompt": @"Restyle into a dreamcore suburban twilight scene: liminal empty-space atmosphere, lavender-blue dusk light, oddly pristine lawns or interiors, distant glowing windows, gentle blur, and subtle surreal details that feel nostalgic rather than frightening. Keep the original subject intact.",
            },
            @{
                @"title": @"Solarpunk Street Fashion",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"city", @"architecture", @"street", @"nature", @"landscape", @"outdoors" ],
                @"prompt": @"Blend the image into a hopeful solarpunk world: sunlit greenery integrated into architecture, transparent solar materials, warm copper and jade accents, community-oriented details, clean air, and bright optimistic cinematic lighting. Preserve the original image composition.",
            },
            @{
                @"title": @"Velvet Aquarium Reflections",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"indoor", @"night", @"water" ],
                @"prompt": @"Make the scene feel as if viewed beside a luxurious dark aquarium: moving water caustics across surfaces, deep teal shadows, slow floating particles, rich velvet-black negative space, and occasional reflections of exotic fish. Keep the subject photorealistic and clearly visible.",
            },
            @{
                @"title": @"Papercraft Diorama",
                @"primary_tags": @[],
                @"prompt": @"Convert the image into an intricate handcrafted paper diorama: layered cut-paper depth, folded edges, visible premium cardstock texture, miniature shadows, soft tabletop lighting, and carefully retained likeness of the main subject.",
            },
            @{
                @"title": @"After-Hours Office Fantasy",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"indoor", @"object", @"product", @"document", @"screenshot", @"night" ],
                @"prompt": @"Turn the ordinary scene into an after-hours office fantasy: warm desk lamps in a darkened space, glowing computer screens, floating paper constellations, subtle photocopier light beams, and cinematic blue-orange contrast. Retain the original subject, pose, and location details.",
            },
            @{
                @"title": @"Analog Western Roadside Romance",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"travel", @"landscape", @"outdoors", @"city", @"street", @"vehicle" ],
                @"prompt": @"Apply a modern analog Western roadside aesthetic: golden-hour desert light, faded motel-sign colors, dusty 35mm grain, sun-bleached denim and red accents, long shadows, and nostalgic Americana framing. Preserve the original person and make all changes feel naturally photographed.",
            },
            @{
                @"title": @"Miniature World Edit",
                @"primary_tags": @[ @"nature", @"landscape", @"outdoors", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"street", @"indoor", @"travel" ],
                @"reference_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal", @"product", @"object", @"vehicle" ],
                @"reference_count": @1,
                @"prompt": @"Use Image 1 as the background environment. Extract the main subject from Image 2 and place it in Image 1 as a tiny, realistic miniature scene—matching lighting, shadows, perspective, and color grading.",
            },
            @{
                @"title": @"Double-Exposure Portrait",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple" ],
                @"reference_tags": @[ @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"street", @"art", @"illustration" ],
                @"reference_count": @1,
                @"prompt": @"Combine the person or main subject from Image 1 with the landscape or textures in Image 2 as an elegant double exposure. Let Image 2 fill the silhouette of Image 1 while preserving key facial details.",
            },
            @{
                @"title": @"Portal Between Worlds",
                @"primary_tags": @[ @"architecture", @"city", @"street", @"indoor", @"nature", @"landscape", @"forest", @"beach", @"water" ],
                @"reference_tags": @[ @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"person", @"pet", @"dog", @"cat" ],
                @"reference_count": @1,
                @"prompt": NSLocalizedString(@"EZGallery.EditImage1SoThatA", nil),
            },
            @{
                @"title": @"Unexpected Companion",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal" ],
                @"reference_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal" ],
                @"reference_count": @1,
                @"prompt": @"Extract the central subject from each image and create a cinematic scene where they are interacting naturally: walking together, sharing an object, or looking at something off-camera. Match scale, lighting, and realistic shadows.",
            },
            @{
                @"title": @"Surreal Reflection",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"water", @"city", @"architecture", @"vehicle", @"indoor" ],
                @"reference_tags": @[ @"person", @"people", @"portrait", @"pet", @"dog", @"cat", @"nature", @"landscape", @"city", @"architecture", @"art" ],
                @"reference_count": @1,
                @"prompt": @"Keep Image 1 mostly unchanged, but replace its reflection in a mirror, lake, window, visor, or polished surface with the scene or subject from Image 2. Make the reflection physically believable.",
            },
            @{
                @"title": @"Nature Takes Over",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"city", @"architecture", @"street", @"indoor", @"product", @"object" ],
                @"reference_tags": @[ @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"pet", @"dog", @"cat", @"animal", @"wildlife" ],
                @"reference_count": @1,
                @"prompt": @"Use Image 1 as the primary photo and incorporate the organic elements from Image 2—flowers, vines, water, clouds, animals, trees, or terrain—so they appear to be naturally growing, flowing, or emerging through the first image.",
            },
            @{
                @"title": @"Movie Poster Crossover",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal", @"city", @"nature", @"landscape", @"product", @"art" ],
                @"reference_tags": @[ @"person", @"people", @"portrait", @"pet", @"dog", @"cat", @"animal", @"city", @"architecture", @"nature", @"landscape", @"art", @"illustration" ],
                @"reference_count": @1,
                @"prompt": @"Combine the main subjects and visual themes of both images into a polished cinematic movie-poster composition. Use dramatic lighting, atmospheric depth, cohesive color grading, and leave subtle open space for a title.",
            },
            @{
                @"title": @"Time-Travel Scene",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal" ],
                @"reference_tags": @[ @"city", @"architecture", @"street", @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"travel", @"art", @"illustration" ],
                @"reference_count": @1,
                @"prompt": @"Place the subject from Image 1 into the era, location, or visual style of Image 2. Preserve the subject’s recognizable identity while adapting wardrobe, lighting, and environmental details to make the blend convincing.",
            },
            @{
                @"title": @"Object Transforms Into Another World",
                @"primary_tags": @[ @"product", @"object", @"vehicle", @"art", @"illustration", @"document", @"screenshot" ],
                @"reference_tags": @[ @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"person", @"people", @"pet", @"animal" ],
                @"reference_count": @1,
                @"prompt": @"Use a major object from Image 1—such as a phone, book, car, cup, painting, television, or piece of clothing—and make it transform into or contain the scene from Image 2, as if Image 2 is spilling out of it.",
            },
            @{
                @"title": @"Split-Reality Composition",
                @"primary_tags": @[],
                @"reference_tags": @[ @"person", @"people", @"portrait", @"pet", @"dog", @"cat", @"animal", @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture", @"street", @"travel", @"art", @"illustration" ],
                @"reference_count": @1,
                @"prompt": @"Create one seamless image where the left side begins as Image 1 and gradually transitions into Image 2 across the center. Blend the subjects, sky, textures, and lighting in a creative but realistic way, with a clear visual story connecting both worlds.",
            },
            @{
                @"title": @"Memory Cabinet",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat" ],
                @"reference_tag_groups": @[
                    @[ @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"city", @"architecture" ],
                    @[ @"product", @"object", @"vehicle", @"art", @"illustration", @"food", @"drink" ],
                ],
                @"prompt": @"Create a cinematic memory-cabinet scene using all three images. Keep the person or animal from Image 1 as the hero; bring one distinctive environmental element from Image 2 and one recognizable object, artwork, food, or vehicle detail from Image 3 into the scene. Do not collage the full photos—make the chosen elements coexist naturally with matched light, scale, shadows, and a single cohesive story.",
            },
            @{
                @"title": @"Three-Stop Daydream",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal" ],
                @"reference_tag_groups": @[
                    @[ @"city", @"architecture", @"street", @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"travel" ],
                    @[ @"person", @"people", @"portrait", @"pet", @"dog", @"cat", @"animal", @"product", @"object", @"vehicle" ],
                ],
                @"prompt": @"Turn Images 1–3 into one believable daydream photograph. Use Image 1 as the central character or subject, borrow the setting or atmosphere of Image 2, and introduce one clear subject or object from Image 3 as a meaningful companion, prop, or distant detail. Preserve the recognizable identity of Image 1. Include one signature contribution from each source, but do not try to reproduce every item from every image.",
            },
            @{
                @"title": @"Four-Image World Builder",
                @"primary_tags": @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal", @"city", @"architecture", @"nature", @"landscape", @"travel" ],
                @"reference_tag_groups": @[
                    @[ @"person", @"people", @"portrait", @"selfie", @"couple", @"pet", @"dog", @"cat", @"animal" ],
                    @[ @"city", @"architecture", @"street", @"nature", @"landscape", @"forest", @"mountain", @"beach", @"water", @"sky", @"travel" ],
                    @[ @"product", @"object", @"vehicle", @"art", @"illustration", @"food", @"drink", @"document" ],
                ],
                @"prompt": @"Build one polished, photorealistic scene from Images 1–4. Treat Image 1 as the composition anchor. Take one unmistakable subject or character from Image 2, one environmental motif from Image 3, and one special prop, artwork, vehicle, food, or graphic detail from Image 4. Every source should leave a recognizable trace, yet use only the strongest element from each rather than combining whole images. Unify perspective, scale, lighting, shadows, and color into a new scene—not a grid or collage.",
            },
        ];
    });
    return recipes;
}

static BOOL EZGalleryTagsIntersect(NSArray<NSString *> *first, NSArray<NSString *> *second) {
    if (first.count == 0 || second.count == 0) return NO;
    NSSet *firstSet = [NSSet setWithArray:first];
    for (NSString *tag in second) if ([firstSet containsObject:tag]) return YES;
    return NO;
}

static NSString *EZGalleryContentDigest(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data.length) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *result = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}

/// The last deduplicated Library listing, kept for the life of the app
/// like the thumbnail cache below. A gallery controller is recreated on
/// every open and used to start from an empty grid, so the Library sat
/// blank until a full directory scan, digest-cache pass, and folder
/// computation finished. Seeding from this listing paints the previous
/// Library immediately; the scan still runs and reconciles any change.
/// Main queue only.
static NSArray<NSString *> *gEZGallerySharedIndexCache = nil;

/// A gallery controller is recreated every time the sheet is opened. Keep its
/// decoded thumbnails alive for the life of the app so reopening the gallery
/// never has to decode the same visible images again.
static NSCache<NSString *, UIImage *> *EZGallerySharedThumbnailCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 300;
        cache.totalCostLimit = 36 * 1024 * 1024;
    });
    return cache;
}

typedef NS_ENUM(NSInteger, EZShareGIFStyle) {
    EZShareGIFStyleOriginalReveal = 0,
    EZShareGIFStyleMotionTransition,
};

static CGRect EZAspectFillRect(CGSize imageSize, CGRect bounds) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return bounds;
    CGFloat scale = MAX(bounds.size.width / imageSize.width, bounds.size.height / imageSize.height);
    CGSize size = CGSizeMake(imageSize.width * scale, imageSize.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2.0,
                      CGRectGetMidY(bounds) - size.height / 2.0, size.width, size.height);
}

static CGRect EZAspectFitRect(CGSize imageSize, CGRect bounds) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return bounds;
    CGFloat scale = MIN(bounds.size.width / imageSize.width, bounds.size.height / imageSize.height);
    CGSize size = CGSizeMake(imageSize.width * scale, imageSize.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2.0,
                      CGRectGetMidY(bounds) - size.height / 2.0,
                      size.width, size.height);
}


// Shared by the gallery + button and the detail editor's reference-image +.
// This intentionally mirrors the coin-store upsell card rather than falling
// back to a plain system action sheet.
static void EZPresentPhotoSourcePicker(UIViewController *presenter,
                                       void (^openPhotos)(void),
                                       void (^openFiles)(void),
                                       void (^openGallery)(void)) {
    UIView *overlay = [[UIView alloc] initWithFrame:presenter.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    overlay.alpha = 0;
    [presenter.view addSubview:overlay];

    CGFloat cardWidth = MIN(340.0, presenter.view.bounds.size.width - 36.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardWidth, openGallery ? 435.0 : 354.0)];
    card.center = CGPointMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds));
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [[UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:0.65] CGColor];
    card.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [overlay addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 25, cardWidth - 40, 30)];
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.5;
    title.text = NSLocalizedString(@"EZGallery.AddToPhotoGallery", nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    [card addSubview:title];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(24, 58, cardWidth - 48, 38)];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = 0.5;
    subtitle.text = NSLocalizedString(@"EZGallery.ChooseASourceForPhotosAnd", nil);
    subtitle.numberOfLines = 2;
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    subtitle.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    [card addSubview:subtitle];

    // `dismissThen` is retained by the button actions, which the card
    // retains — capturing the overlay/card strongly here closed a retain
    // cycle that leaked the whole card on every presentation. The guard
    // also stops a second tap inside the 0.2s fade from running the
    // action twice.
    __weak UIView *weakOverlay = overlay;
    __weak UIView *weakCard = card;
    __block BOOL cardDismissing = NO;
    void (^dismissThen)(void (^)(void)) = ^(void (^completion)(void)) {
        if (cardDismissing) return;
        cardDismissing = YES;
        UIView *strongOverlay = weakOverlay;
        UIView *strongCard = weakCard;
        if (!strongOverlay) { if (completion) completion(); return; }
        [UIView animateWithDuration:0.20 animations:^{
            strongOverlay.alpha = 0;
            strongCard.transform = CGAffineTransformMakeScale(0.90, 0.90);
        } completion:^(BOOL finished) {
            [strongOverlay removeFromSuperview];
            if (completion) completion();
        }];
    };
    void (^addSourceButton)(NSString *, NSString *, NSString *, UIColor *, CGFloat, void (^)(void)) =
    ^(NSString *titleText, NSString *detailText, NSString *symbol, UIColor *accent, CGFloat y, void (^handler)(void)) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(22, y, cardWidth - 44, 72);
        button.backgroundColor = [accent colorWithAlphaComponent:0.16];
        button.layer.cornerRadius = 16.0;
        button.layer.borderWidth = 1.0;
        button.layer.borderColor = [accent colorWithAlphaComponent:0.48].CGColor;
        button.tintColor = accent;
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:23 weight:UIImageSymbolWeightSemibold];
        [button setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 18, 0, 0);
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            dismissThen(handler);
        }] forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:button];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(64, 12, button.bounds.size.width - 80, 24)];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5;
        label.text = titleText;
        label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        label.textColor = [UIColor whiteColor];
        label.userInteractionEnabled = NO;
        [button addSubview:label];
        UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(64, 37, button.bounds.size.width - 80, 32)];
        detail.numberOfLines = 2;
        detail.text = detailText;
        detail.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        detail.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
        detail.userInteractionEnabled = NO;
        [button addSubview:detail];
    };
    addSourceButton(NSLocalizedString(@"EZGallery.PhotoLibrary", nil), NSLocalizedString(@"EZGallery.PhotosAlbumsAndRecentCaptures", nil), @"photo.on.rectangle.angled",
                    [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0], 112.0, openPhotos);
    addSourceButton(NSLocalizedString(@"EZGallery.FilesCloudProviders", nil), NSLocalizedString(@"EZGallery.FilesDropboxGoogleDriveBoxAnd", nil), @"folder.fill",
                    [UIColor colorWithRed:0.47 green:0.52 blue:1.0 alpha:1.0], 193.0, openFiles);
    if (openGallery) {
        addSourceButton(NSLocalizedString(@"EZGallery.OpenFromGallery", nil), NSLocalizedString(@"EZGallery.UseASavedImageWithoutImporting", nil), @"photo.stack",
                        [UIColor systemPurpleColor], 274.0, openGallery);
    }

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(40, openGallery ? 363.0 : 282.0, cardWidth - 80, 42);
    [cancel setTitle:NSLocalizedString(@"EZGallery.Cancel", nil) forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:0.75 alpha:1.0] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [cancel addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        dismissThen(nil);
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.76 initialSpringVelocity:0.45
                        options:UIViewAnimationOptionCurveEaseOut animations:^{
        overlay.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}


// The controller actually on screen: results and progress land here,
// not on a presenter buried under the sound picker or video player.
static UIViewController *EZGalleryTopmostViewController(UIViewController *presenter) {
    UIViewController *host = presenter;
    while (host.presentedViewController &&
           !host.presentedViewController.isBeingDismissed) {
        host = host.presentedViewController;
    }
    return host;
}

// One wording for every save outcome, partial in either direction.
static void EZGallerySaveResultText(NSString *galleryPath, NSError *error,
                                    NSString **titleOut, NSString **messageOut) {
    BOOL photosOnly = error.code == EZMediaSavePhotosOnlyErrorCode &&
                      [error.domain isEqualToString:@"EZMediaTools"];
    if (!error) {
        *titleOut = NSLocalizedString(@"EZMedia.SavedVideo", nil);
        *messageOut = NSLocalizedString(@"EZMedia.SavedToGalleryAndPhotos", nil);
    } else if (galleryPath) {
        *titleOut = NSLocalizedString(@"EZMedia.CouldNotSaveVideo", nil);
        *messageOut = [NSString stringWithFormat:
            NSLocalizedString(@"EZMedia.SavedToGalleryOnly", nil),
            error.localizedDescription ?: @""];
    } else if (photosOnly) {
        // Saved, just not to the gallery: the title says saved and the
        // message carries why the gallery copy failed.
        *titleOut = NSLocalizedString(@"EZMedia.SavedVideo", nil);
        *messageOut = error.localizedDescription
            ?: NSLocalizedString(@"EZMedia.CouldNotSaveVideo", nil);
    } else {
        *titleOut = NSLocalizedString(@"EZMedia.CouldNotSaveVideo", nil);
        *messageOut = error.localizedDescription
            ?: NSLocalizedString(@"EZMedia.CouldNotSaveToPhotos", nil);
    }
}

// Visible working state for convert / add-sound / save, in the same
// card language. Returns the overlay to remove when the work ends.
static UIView *EZShowGalleryMediaProgress(UIViewController *presenter, NSString *title) {
    UIViewController *host = EZGalleryTopmostViewController(presenter);
    if (!host.view.window) return nil;
    UIView *overlay = [[UIView alloc] initWithFrame:host.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    [host.view addSubview:overlay];
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [[UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:0.65] CGColor];
    [overlay addSubview:card];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    spinner.color = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    [spinner startAnimating];
    [card addSubview:spinner];
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.numberOfLines = 0;
    label.text = title;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    label.textColor = UIColor.whiteColor;
    [card addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToConstant:320],
        [spinner.topAnchor constraintEqualToAnchor:card.topAnchor constant:26],
        [spinner.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [label.topAnchor constraintEqualToAnchor:spinner.bottomAnchor constant:16],
        [label.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [label.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-26],
    ]];
    return overlay;
}

// Styled result card for media actions (convert / add sound / save),
// matching the export picker card. Never a stock alert. The card sizes
// to its text at full size — long localized or error text wraps and
// scrolls instead of clipping — and stays centered on rotation.
static void EZPresentGalleryMediaMessage(UIViewController *presenter,
                                         NSString *title, NSString *message) {
    UIViewController *host = EZGalleryTopmostViewController(presenter);
    if (!host.view.window) return;
    if ([host.view viewWithTag:9917]) return; // one result card at a time
    UIView *overlay = [[UIView alloc] initWithFrame:host.view.bounds];
    overlay.tag = 9917;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    [host.view addSubview:overlay];
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [[UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:0.65] CGColor];
    [overlay addSubview:card];
    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.numberOfLines = 0;
    titleLabel.text = title;
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    titleLabel.textColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    [card addSubview:titleLabel];
    UIScrollView *messageScroll = [UIScrollView new];
    messageScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:messageScroll];
    UILabel *messageLabel = [UILabel new];
    messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    messageLabel.numberOfLines = 0;
    messageLabel.text = message;
    messageLabel.textAlignment = NSTextAlignmentCenter;
    messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    messageLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    [messageScroll addSubview:messageLabel];
    UIButton *ok = [UIButton buttonWithType:UIButtonTypeSystem];
    ok.translatesAutoresizingMaskIntoConstraints = NO;
    [ok setTitle:NSLocalizedString(@"OK", nil) forState:UIControlStateNormal];
    [ok setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    ok.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    ok.titleLabel.numberOfLines = 0;
    ok.titleLabel.textAlignment = NSTextAlignmentCenter;
    ok.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    __weak UIView *weakOverlay = overlay;
    [ok addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        [weakOverlay removeFromSuperview];
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:ok];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:18],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-18],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.topAnchor constant:18],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.bottomAnchor constant:-18],
        [card.widthAnchor constraintLessThanOrEqualToConstant:350],
        [card.widthAnchor constraintGreaterThanOrEqualToConstant:240],
        [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [messageScroll.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12],
        [messageScroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [messageScroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [messageScroll.heightAnchor constraintLessThanOrEqualToAnchor:overlay.heightAnchor multiplier:0.4],
        [messageLabel.topAnchor constraintEqualToAnchor:messageScroll.contentLayoutGuide.topAnchor],
        [messageLabel.bottomAnchor constraintEqualToAnchor:messageScroll.contentLayoutGuide.bottomAnchor],
        [messageLabel.leadingAnchor constraintEqualToAnchor:messageScroll.contentLayoutGuide.leadingAnchor],
        [messageLabel.trailingAnchor constraintEqualToAnchor:messageScroll.contentLayoutGuide.trailingAnchor],
        [messageLabel.widthAnchor constraintEqualToAnchor:messageScroll.frameLayoutGuide.widthAnchor],
        [ok.topAnchor constraintEqualToAnchor:messageScroll.bottomAnchor constant:18],
        [ok.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [ok.leadingAnchor constraintGreaterThanOrEqualToAnchor:card.leadingAnchor constant:40],
        [ok.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-40],
        [ok.heightAnchor constraintGreaterThanOrEqualToConstant:38],
        [ok.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
    ]];
    // Grow with the message up to the cap above, then scroll.
    NSLayoutConstraint *messageHeight =
        [messageScroll.heightAnchor constraintEqualToAnchor:messageLabel.heightAnchor];
    messageHeight.priority = UILayoutPriorityDefaultHigh;
    messageHeight.active = YES;
}

static void EZPresentPhotoExportPicker(UIViewController *presenter, BOOL hasEdit,
                                       void (^revealGIF)(void), void (^motionGIF)(void),
                                       void (^shareWithOriginal)(void), void (^shareClean)(void),
                                       void (^download)(void),
                                       void (^convertGIF)(void), void (^addSound)(void)) {
    UIView *overlay = [[UIView alloc] initWithFrame:presenter.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    overlay.alpha = 0;
    [presenter.view addSubview:overlay];

    NSArray<NSDictionary *> *options = hasEdit ? @[
        @{@"title": NSLocalizedString(@"EZGallery.Export.GIFReveal", nil), @"icon": @"rectangle.inset.filled.and.person.filled", @"color": [UIColor systemPurpleColor], @"action": revealGIF ?: ^{}},
        @{@"title": NSLocalizedString(@"EZGallery.Export.GIFMotion", nil), @"icon": @"sparkles.rectangle.stack", @"color": [UIColor systemIndigoColor], @"action": motionGIF ?: ^{}},
        @{@"title": NSLocalizedString(@"EZGallery.Export.ShareOriginal", nil), @"icon": @"rectangle.inset.filled", @"color": [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0], @"action": shareWithOriginal ?: ^{}},
        @{@"title": NSLocalizedString(@"EZGallery.Export.ShareClean", nil), @"icon": @"square.and.arrow.up", @"color": [UIColor systemTealColor], @"action": shareClean ?: ^{}},
        @{@"title": NSLocalizedString(@"EZGallery.Export.Download", nil), @"icon": @"arrow.down.to.line", @"color": [UIColor systemOrangeColor], @"action": download ?: ^{}},
    ] : @[
        @{@"title": NSLocalizedString(@"EZGallery.Export.ShareClean", nil), @"icon": @"square.and.arrow.up", @"color": [UIColor systemTealColor], @"action": shareClean ?: ^{}},
        @{@"title": NSLocalizedString(@"EZGallery.Export.Download", nil), @"icon": @"arrow.down.to.line", @"color": [UIColor systemOrangeColor], @"action": download ?: ^{}},
    ];
    if (convertGIF || addSound) {
        NSMutableArray<NSDictionary *> *extra = [options mutableCopy];
        if (convertGIF) {
            [extra addObject:@{@"title": NSLocalizedString(@"EZMedia.ConvertGIFToVideo", nil),
                               @"icon": @"film", @"color": [UIColor systemPurpleColor],
                               @"action": convertGIF}];
        }
        if (addSound) {
            [extra addObject:@{@"title": NSLocalizedString(@"EZMedia.AddSound", nil),
                               @"icon": @"waveform", @"color": [UIColor systemIndigoColor],
                               @"action": addSound}];
        }
        options = [extra copy];
    }
    CGFloat cardWidth = MIN(350.0, presenter.view.bounds.size.width - 36.0);
    CGFloat cardHeight = 129.0 + options.count * 51.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardWidth, cardHeight)];
    card.center = CGPointMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds));
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [[UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:0.65] CGColor];
    card.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [overlay addSubview:card];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 22, cardWidth - 40, 28)];
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.5;
    title.text = NSLocalizedString(@"EZGallery.Export.Title", nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    [card addSubview:title];
    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(24, 51, cardWidth - 48, 22)];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = 0.5;
    subtitle.text = NSLocalizedString(@"EZGallery.Export.Subtitle", nil);
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    subtitle.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    [card addSubview:subtitle];
    // Same retain-cycle shape as the delete card: `dismissThen` is kept
    // by the button actions, so the overlay/card must be weak inside it.
    __weak UIView *weakOverlay = overlay;
    __weak UIView *weakCard = card;
    __block BOOL cardDismissing = NO;
    void (^dismissThen)(void (^)(void)) = ^(void (^completion)(void)) {
        if (cardDismissing) return;
        cardDismissing = YES;
        UIView *strongOverlay = weakOverlay;
        UIView *strongCard = weakCard;
        if (!strongOverlay) { if (completion) completion(); return; }
        [UIView animateWithDuration:0.20 animations:^{ strongOverlay.alpha = 0; strongCard.transform = CGAffineTransformMakeScale(0.90, 0.90); }
                         completion:^(BOOL finished) { [strongOverlay removeFromSuperview]; if (completion) completion(); }];
    };
    CGFloat y = 83.0;
    for (NSDictionary *option in options) {
        UIColor *color = option[@"color"];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(20, y, cardWidth - 40, 43);
        button.backgroundColor = [color colorWithAlphaComponent:0.16];
        button.layer.cornerRadius = 13.0;
        button.layer.borderWidth = 1.0;
        button.layer.borderColor = [color colorWithAlphaComponent:0.45].CGColor;
        button.tintColor = color;
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 0);
        [button setImage:[UIImage systemImageNamed:option[@"icon"]] forState:UIControlStateNormal];
        [button setTitle:[@"  " stringByAppendingString:option[@"title"]] forState:UIControlStateNormal];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
        void (^action)(void) = option[@"action"];
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *actionControl) { dismissThen(action); }]
      forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:button];
        y += 51.0;
    }
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(40, cardHeight - 48, cardWidth - 80, 34);
    [cancel setTitle:NSLocalizedString(@"EZGallery.Export.Cancel", nil) forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:0.75 alpha:1.0] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [cancel addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) { dismissThen(nil); }]
  forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.76 initialSpringVelocity:0.45 options:0
                     animations:^{ overlay.alpha = 1; card.transform = CGAffineTransformIdentity; } completion:nil];
}

static NSString *EZGalleryPromptForPath(NSString *path) {
    NSDictionary *prompts = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:kGalleryImagePromptsKey];
    NSString *prompt = [prompts[path] isKindOfClass:[NSString class]] ? prompts[path] : nil;
    if (!prompt.length && [path isEqualToString:[[NSUserDefaults standardUserDefaults]
                                           stringForKey:@"lastImageLocalPath"]]) {
        prompt = [[NSUserDefaults standardUserDefaults] stringForKey:@"lastImagePrompt"];
    }
    return prompt;
}

// ── Thumbnail cell ─────────────────────────────────────────────────────────────

@interface EZGalleryCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView  *imageView;
@property (nonatomic, strong) UIView       *selectionOverlay;
@property (nonatomic, strong) UIView       *shimmerView;
@property (nonatomic, strong) UIView       *durationBadge;
@property (nonatomic, strong) UILabel      *durationLabel;
- (void)setImage:(UIImage * _Nullable)image;
- (void)startShimmer;
- (void)setDurationText:(NSString * _Nullable)text;
@end

@implementation EZGalleryCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.clipsToBounds = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1];

        self.imageView = [[UIImageView alloc] initWithFrame:self.contentView.bounds];
        self.imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.imageView.contentMode      = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds    = YES;
        [self.contentView addSubview:self.imageView];

        // Subtle shimmer placeholder
        self.shimmerView = [[UIView alloc] initWithFrame:self.contentView.bounds];
        self.shimmerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.shimmerView.backgroundColor  = [UIColor colorWithWhite:0.18 alpha:1];
        self.shimmerView.hidden = YES;
        [self.contentView addSubview:self.shimmerView];

        // Selection highlight
        self.selectionOverlay = [[UIView alloc] initWithFrame:self.contentView.bounds];
        self.selectionOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.selectionOverlay.backgroundColor  = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:0.22];
        self.selectionOverlay.alpha = 0;
        [self.contentView addSubview:self.selectionOverlay];

        // Video length badge, bottom-right. Hidden for photos.
        self.durationBadge = [[UIView alloc] init];
        self.durationBadge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        self.durationBadge.layer.cornerRadius = 5;
        self.durationBadge.clipsToBounds = YES;
        self.durationBadge.hidden = YES;
        [self.contentView addSubview:self.durationBadge];
        self.durationLabel = [[UILabel alloc] init];
        self.durationLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        self.durationLabel.textColor = UIColor.whiteColor;
        self.durationLabel.textAlignment = NSTextAlignmentCenter;
        [self.durationBadge addSubview:self.durationLabel];
    }
    return self;
}

- (void)setImage:(UIImage *)image {
    [self.shimmerView.layer removeAllAnimations];
    self.shimmerView.hidden = YES;
    self.imageView.alpha = 0;
    self.imageView.image = image;
    [UIView animateWithDuration:0.25 animations:^{ self.imageView.alpha = 1; }];
}

- (void)startShimmer {
    self.imageView.image    = nil;
    self.shimmerView.hidden = NO;
    [UIView animateWithDuration:0.9
                          delay:0
                        options:UIViewAnimationOptionAutoreverse | UIViewAnimationOptionRepeat
                     animations:^{ self.shimmerView.alpha = 0.4; }
                     completion:nil];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.imageView.image    = nil;
    self.shimmerView.hidden = YES;
    [self.shimmerView.layer removeAllAnimations];
    self.shimmerView.alpha  = 1;
    self.selectionOverlay.alpha = 0;
    [self setDurationText:nil];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.selectionOverlay.alpha = highlighted ? 1 : 0;
        self.transform = highlighted ? CGAffineTransformMakeScale(0.96, 0.96) : CGAffineTransformIdentity;
    }];
}

- (void)setSelected:(BOOL)selected {
    [super setSelected:selected];
    self.selectionOverlay.alpha = selected ? 1.0 : 0.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.durationBadge.hidden) return;
    [self.durationLabel sizeToFit];
    CGFloat w = self.durationLabel.bounds.size.width + 12;
    CGFloat h = self.durationLabel.bounds.size.height + 8;
    self.durationBadge.frame = CGRectMake(self.contentView.bounds.size.width - w - 6,
                                          self.contentView.bounds.size.height - h - 6, w, h);
    self.durationLabel.frame = self.durationBadge.bounds;
}

- (void)setDurationText:(NSString *)text {
    self.durationLabel.text = text;
    self.durationBadge.hidden = (text.length == 0);
    [self setNeedsLayout];
}

@end

// ── Folder (album) cell ───────────────────────────────────────────────────────
// Stock Photos shape: a square cover, the folder name under it at full
// size, and the item count under that. An empty folder shows its icon on
// a card instead of a cover, so the default folders are always visible.

@interface EZGalleryFolderCell : UICollectionViewCell
- (void)configureWithTitle:(NSString *)title
                     count:(NSUInteger)count
                  iconName:(NSString *)iconName
                     cover:(UIImage * _Nullable)cover;
- (void)setCover:(UIImage * _Nullable)cover;
@end

@implementation EZGalleryFolderCell {
    UIImageView *_coverView;
    UIImageView *_iconView;
    UILabel *_titleLabel;
    UILabel *_countLabel;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _coverView = [[UIImageView alloc] init];
        _coverView.contentMode = UIViewContentModeScaleAspectFill;
        _coverView.clipsToBounds = YES;
        _coverView.layer.cornerRadius = 12.0;
        _coverView.backgroundColor = [UIColor colorWithWhite:0.14 alpha:1.0];
        [self.contentView addSubview:_coverView];

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeCenter;
        _iconView.tintColor = [EZTheme goldColor];
        [self.contentView addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.numberOfLines = 1;
        [self.contentView addSubview:_titleLabel];

        _countLabel = [[UILabel alloc] init];
        _countLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        _countLabel.textColor = [EZTheme secondaryTextColor];
        _countLabel.numberOfLines = 1;
        [self.contentView addSubview:_countLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.contentView.bounds);
    _coverView.frame = CGRectMake(0, 0, width, width);
    _iconView.frame = _coverView.frame;
    _titleLabel.frame = CGRectMake(2, width + 8, width - 4, 22);
    _countLabel.frame = CGRectMake(2, width + 31, width - 4, 18);
}

- (void)configureWithTitle:(NSString *)title
                     count:(NSUInteger)count
                  iconName:(NSString *)iconName
                     cover:(UIImage * _Nullable)cover {
    _titleLabel.text = title;
    _countLabel.text = count == 1
        ? NSLocalizedString(@"EZGallery.FolderItemCountOne", nil)
        : [NSString stringWithFormat:NSLocalizedString(@"EZGallery.FolderItemCount", nil),
                                     (unsigned long)count];
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightRegular];
    _iconView.image = [UIImage systemImageNamed:iconName withConfiguration:cfg];
    [self setCover:cover];
    self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title, _countLabel.text];
}

- (void)setCover:(UIImage * _Nullable)cover {
    _coverView.image = cover;
    _iconView.hidden = cover != nil;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _coverView.image = nil;
    _iconView.hidden = NO;
    _titleLabel.text = nil;
    _countLabel.text = nil;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.97, 0.97)
                                     : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.85 : 1.0;
    }];
}

@end

// ── Detail / preview view controller ─────────────────────────────────────────
// Presented as a sheet from within the gallery.

@interface EZPhotoDetailViewController () <UITextViewDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate,
                                            UIContextMenuInteractionDelegate>
- (void)setupImageEditingControls;
- (void)layoutImageEditingControls;
- (CGFloat)editPromptHeight;
- (void)layoutProcessingOverlay;
- (void)layoutImagePresentation;
- (void)rebuildImageGridViewsForImages:(NSArray<UIImage *> *)images;
- (void)clearVariationResults;
- (void)keyboardWillChange:(NSNotification *)notification;
- (void)addEditImageTapped;
- (void)addPickedEditImage:(UIImage *)image;
- (void)surpriseMeTapped;
- (void)resetEditSourcesToCurrentPhoto;
- (NSArray<NSString *> *)surpriseReferencePathsForTags:(NSArray<NSString *> *)wantedTags
                                                 maximum:(NSUInteger)maximum
                                         manifestEntries:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)manifestEntries;
- (NSArray<NSString *> *)surpriseReferencePathsForTagGroups:(NSArray<NSArray<NSString *> *> *)tagGroups
                                              manifestEntries:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)manifestEntries;
- (void)updateImageSummary;
- (void)galleryManifestDidChange:(NSNotification *)notification;
- (UIImage *)compositeEditSourceImage;
- (UIImage *)compositeImageForSources:(NSArray<UIImage *> *)sources;
- (void)handleImageEditStreamEvent:(NSDictionary *)event;
- (void)updateImageEditProgress:(CGFloat)progress status:(NSString * _Nullable)status;
- (void)advanceImageEditProgressEstimate;
- (void)startGalleryImageEditStreamWithToken:(NSString *)token
                                        body:(NSDictionary *)body
                                  retryCount:(NSInteger)retryCount
                                       event:(EZGalleryImageStreamEventBlock)event
                                  completion:(EZGalleryImageStreamCompletionBlock)completion;
- (BOOL)shouldRetryLastImageEditFailure;
- (void)sendImageEditTapped;
- (NSData *)PNGDataForImage:(UIImage *)image;
- (void)setImageEditing:(BOOL)editing;
- (void)startProcessingAnimation;
- (void)stopProcessingAnimationWithCompletion:(void (^ _Nullable)(void))completion;
- (void)finishImageEditWithImages:(NSArray<UIImage *> * _Nullable)editedImages
                             error:(NSString * _Nullable)errorMessage;
- (void)showImageEditError:(NSString *)message;
- (void)presentGalleryImageQualityPaywall;
- (BOOL)isGalleryImageEditInsufficientCoinsValue:(id _Nullable)value;
- (void)presentGalleryImageEditCoinStore;
- (UIImage *)shareImageWithBranding;
- (UIImage *)shareImageWithBrandingForImage:(UIImage *)image showOriginalCard:(BOOL)showOriginalCard;
- (CGRect)originalCardRectInImageArea:(CGRect)imageArea border:(CGFloat)border;
- (NSURL *)animatedShareGIFURLWithStyle:(EZShareGIFStyle)style;
- (UIImage *)originalRevealFrameForProgress:(CGFloat)progress;
- (UIImage *)motionTransitionFrameFrom:(UIImage *)before to:(UIImage *)after progress:(CGFloat)progress;
- (UIMenu *)shareMenu;
- (void)shareBrandedImage;
- (void)shareBrandedImageWithOriginalCard:(BOOL)showOriginalCard;
- (void)shareGIFWithStyle:(EZShareGIFStyle)style;
- (void)downloadTapped;
- (void)showImageSettings;
- (void)showPhotoAtGalleryIndex:(NSUInteger)index animated:(BOOL)animated;
@end

@implementation EZPhotoDetailViewController {
    UIScrollView      *_scrollView;
    UITapGestureRecognizer *_doubleTapRecognizer;
    UIView             *_imageCanvas;
    UIImageView       *_imageView;
    UIImage           *_originalImageForShare;
    // The asset selected when the edit began. It must never be reassigned or
    // removed as a side effect of creating a generated result.
    NSString          *_editSourceFilePath;
    NSMutableArray<UIImageView *> *_imageGridViews;
    // Variations from the last finished edit, shown together in the
    // 2-4 grid. Separate from the edit sources: the next edit still
    // starts from the single selected photo, not from every variation.
    NSArray<UIImage *> *_variationResultImages;
    NSArray<NSString *> *_variationResultPaths;
    NSMutableArray<UIImage *> *_editSourceImages;
    NSMutableArray<NSString *> *_editSourcePaths;
    NSArray<NSString *> *_lastSurpriseReferencePaths;
    UIVisualEffectView *_toolbar;
    UIButton          *_askButton;
    UIButton          *_surpriseButton;
    UIButton          *_useInGameButton;
    UIButton          *_shareButton;
    UIButton          *_downloadButton;
    UIButton          *_imageSettingsButton;
    UIButton          *_deleteButton;
    UILabel           *_filenameLabel;

    // Photo analysis error strip below the photo (tracker #109: the summary
    // itself is metadata and is only surfaced when the analysis failed).
    // The nav-bar prompt used to carry it, but the prompt is a tiny label
    // and a long summary was barely readable there.
    UITextView        *_analysisTextView;
    UIView            *_analysisSeparator;

    // EZPhotoAIEditorPatchInstalled
    UITextView        *_editPromptField;
    UILabel           *_editPromptPlaceholderLabel;
    UIButton          *_addImageButton;
    UILabel           *_sourceCountLabel;
    UIButton          *_sendEditButton;
    UIView            *_processingOverlay;
    UIVisualEffectView *_processingBlurView;
    // The animated colour wave from the original gallery edit experience.
    CAGradientLayer   *_processingLavaLayer;
    UIImageView       *_processingPreviewImageView;
    UIView            *_processingProgressView;
    CAShapeLayer      *_processingProgressTrackLayer;
    CAShapeLayer      *_processingProgressLayer;
    UILabel           *_processingProgressLabel;
    UIActivityIndicatorView *_editSpinner;
    UILabel           *_processingStatusLabel;
    UILabel           *_editErrorLabel;
    NSTimer           *_imageEditProgressTimer;
    NSURLSessionDataTask *_imageEditTask;
    EZImageEventStream *_imageEditStream;
    BOOL               _isEditingImage;
    BOOL               _hasEditedImage;
    NSUInteger         _galleryIndex;
    BOOL               _isRetryingImageEdit;
    BOOL               _imageEditUsageAuthorized;
    BOOL               _imageEditUsageLogPending;
    BOOL               _lastImageEditFailureWasTransient;
    // One id per user-initiated edit: automatic retries reuse it so the
    // server dedupes the charge and returns the existing job outcome.
    NSString          *_imageEditClientRequestID;
    BOOL               _lastImageEditFailureRefunded;
    BOOL               _lastImageEditResumeDeadline;
    // Variations that could not be downloaded/saved locally on a partial
    // success; the undelivered-image sweep is asked to recover them.
    NSInteger          _imageEditMissingVariationCount;
    NSInteger          _imageEditRetryCount;
    // PNG payloads encoded off the main thread for the current edit
    // sources; reused across the entitlement re-entry and retries.
    NSArray<UIImage *> *_preparedPayloadSources;
    NSArray<NSString *> *_preparedImagePayloads;
    NSString           *_preparedCompatibilityPayload;
    CGFloat            _imageEditProgress;
    CGFloat            _keyboardOverlap;
    BOOL               _hasReceivedImageStreamPreview;
    // Convert / add-sound run for seconds with no other sign of life:
    // one at a time, with a visible progress card until the result.
    BOOL               _mediaWorkInFlight;
    UIView            *_mediaProgressOverlay;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.04 blue:0.10 alpha:1.0];
    EZPinPhotoNavigationSheet(self.navigationController);

    _editSourceImages = [NSMutableArray arrayWithObject:self.image];
    _originalImageForShare = self.image;
    _editSourcePaths = [NSMutableArray array];
    if (self.filePath.length) {
        [_editSourcePaths addObject:self.filePath];
        _editSourceFilePath = [self.filePath copy];
    }

    [self setupScrollView];
    [self setupToolbar];
    [self setupAnalysisView];
    [self setupNavBar];
    [self setupImageEditingControls];
    [self updateImageSummary];

    _galleryIndex = self.galleryIndex;
    UISwipeGestureRecognizer *swipeLeft = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleGallerySwipe:)];
    swipeLeft.direction = UISwipeGestureRecognizerDirectionLeft;
    [self.view addGestureRecognizer:swipeLeft];
    UISwipeGestureRecognizer *swipeRight = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleGallerySwipe:)];
    swipeRight.direction = UISwipeGestureRecognizerDirectionRight;
    [self.view addGestureRecognizer:swipeRight];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(keyboardWillChange:)
                   name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardWillChange:)
                   name:UIKeyboardWillHideNotification object:nil];
    [center addObserver:self selector:@selector(galleryManifestDidChange:)
                   name:EZPhotoGalleryManifestDidChangeNotification object:nil];
}

- (void)setupNavBar {
    UIBarButtonItem *dismissItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"chevron.down.circle.fill"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(dismiss)];
    dismissItem.tintColor = [UIColor colorWithWhite:0.6 alpha:1];

    _downloadButton = [self makeIconButton:@"arrow.down.to.line"
                                     color:[UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0]];
    _downloadButton.frame = CGRectMake(0, 0, 36, 36);
    [_downloadButton addTarget:self action:@selector(downloadTapped)
              forControlEvents:UIControlEventTouchUpInside];
    _imageSettingsButton = [self makeIconButton:@"slider.horizontal.3"
                                           color:[UIColor colorWithRed:0.10 green:0.64 blue:1.0 alpha:1.0]];
    _imageSettingsButton.frame = CGRectMake(0, 0, 36, 36);
    [_imageSettingsButton addTarget:self action:@selector(showImageSettings)
                   forControlEvents:UIControlEventTouchUpInside];
    _imageSettingsButton.accessibilityLabel = NSLocalizedString(@"EZGallery.ImageSettings", nil);
    self.navigationItem.leftBarButtonItems = @[
        dismissItem,
        [[UIBarButtonItem alloc] initWithCustomView:_downloadButton],
        [[UIBarButtonItem alloc] initWithCustomView:_imageSettingsButton]
    ];

    _shareButton = [self makeIconButton:@"square.and.arrow.up" color:[UIColor colorWithWhite:0.75 alpha:1]];
    _shareButton.frame = CGRectMake(0, 0, 36, 36);
    [_shareButton addTarget:self action:@selector(shareTapped) forControlEvents:UIControlEventTouchUpInside];
    _deleteButton = [self makeIconButton:@"trash" color:[UIColor systemRedColor]];
    _deleteButton.frame = CGRectMake(0, 0, 36, 36);
    [_deleteButton addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithCustomView:_deleteButton],
        [[UIBarButtonItem alloc] initWithCustomView:_shareButton]
    ];

    // Attachment filenames are implementation details and are often UUIDs.
    self.title = @"";
}

- (void)galleryManifestDidChange:(NSNotification *)notification {
    NSString *changedPath = notification.userInfo[@"path"];
    if (changedPath.length == 0 || [changedPath isEqualToString:self.filePath]) {
        [self updateImageSummary];
    }
}

- (void)updateImageSummary {
    NSDictionary *entry = [[EZPhotoGalleryAnalysisService sharedService]
        manifestEntryForPath:self.filePath];
    // The analysis is metadata, not user-facing content (tracker #109, the
    // tester's corrected direction, confirmed 2026-12-07): the strip below
    // the photo stays hidden unless the analysis failed, in which case it
    // shows the error. The summary itself is still stored in the manifest
    // and used by features like Surprise Me — it is just never displayed.
    self.navigationItem.prompt = nil;
    NSString *analysisError = [entry[@"last_error"] isKindOfClass:[NSString class]] ? entry[@"last_error"] : nil;
    _analysisTextView.text = analysisError.length
        ? [NSString stringWithFormat:@"⚠️ Photo analysis failed: %@", analysisError]
        : nil;
    _analysisTextView.textColor = [UIColor systemRedColor];
    [self.view setNeedsLayout];
}

// The error strip: full-width, 17pt, scrollable, below the photo and
// above the edit toolbar. Hidden entirely unless the analysis failed.
- (void)setupAnalysisView {
    _analysisTextView = [[UITextView alloc] initWithFrame:CGRectZero];
    _analysisTextView.backgroundColor = [UIColor clearColor];
    _analysisTextView.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _analysisTextView.font = [UIFont systemFontOfSize:17.0];
    _analysisTextView.textContainerInset = UIEdgeInsetsMake(10.0, 16.0, 10.0, 16.0);
    _analysisTextView.editable = NO;
    _analysisTextView.selectable = YES;
    _analysisTextView.scrollEnabled = YES;
    _analysisTextView.showsVerticalScrollIndicator = YES;
    _analysisTextView.text = nil;
    [self.view addSubview:_analysisTextView];

    _analysisSeparator = [[UIView alloc] initWithFrame:CGRectZero];
    _analysisSeparator.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
    [self.view addSubview:_analysisSeparator];
}

- (CGFloat)analysisStripHeight {
    if (_analysisTextView.text.length == 0) return 0.0;
    CGSize fit = [_analysisTextView sizeThatFits:
        CGSizeMake(CGRectGetWidth(self.view.bounds), CGFLOAT_MAX)];
    return MIN(132.0, MAX(44.0, fit.height));
}

- (void)setupScrollView {
    _scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrollView.backgroundColor  = [UIColor clearColor];
    _scrollView.minimumZoomScale = 1.0;
    _scrollView.maximumZoomScale = 5.0;
    _scrollView.showsVerticalScrollIndicator   = NO;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _scrollView.delegate = (id<UIScrollViewDelegate>)self;
    [self.view addSubview:_scrollView];

    _imageCanvas = [[UIView alloc] init];
    _imageCanvas.clipsToBounds = YES;
    [_scrollView addSubview:_imageCanvas];

    _imageView = [[UIImageView alloc] initWithImage:self.image];
    _imageView.contentMode   = UIViewContentModeScaleAspectFit;
    _imageView.clipsToBounds = NO;
    [_imageCanvas addSubview:_imageView];
    _imageGridViews = [NSMutableArray arrayWithObject:_imageView];

    // Double-tap to zoom
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    _doubleTapRecognizer = doubleTap;
    [_scrollView addGestureRecognizer:doubleTap];
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _imageCanvas;
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    [self centerImageView];
}

- (void)centerImageView {
    CGSize  boundsSize  = _scrollView.bounds.size;
    CGRect  frameToCenter = _imageCanvas.frame;
    frameToCenter.origin.x = frameToCenter.size.width < boundsSize.width
        ? (boundsSize.width - frameToCenter.size.width) / 2 : 0;
    frameToCenter.origin.y = frameToCenter.size.height < boundsSize.height
        ? (boundsSize.height - frameToCenter.size.height) / 2 : 0;
    _imageCanvas.frame = frameToCenter;
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if (_scrollView.zoomScale > 1.0) {
        [_scrollView setZoomScale:1.0 animated:YES];
    } else {
    CGPoint  pt   = [tap locationInView:_imageCanvas];
        CGRect   rect = CGRectMake(pt.x - 60, pt.y - 60, 120, 120);
        [_scrollView zoomToRect:rect animated:YES];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat toolbarH = 184 + ([self editPromptHeight] - 56.0) + self.view.safeAreaInsets.bottom;
    CGFloat topInset = self.view.safeAreaInsets.top;
    CGFloat availableHeight = self.view.bounds.size.height - _keyboardOverlap;
    CGFloat analysisH = [self analysisStripHeight];
    CGFloat imageAreaH = MAX(0.0, availableHeight - toolbarH - analysisH);

    _scrollView.frame = CGRectMake(0, topInset, self.view.bounds.size.width, MAX(0, imageAreaH - topInset));

    _analysisSeparator.hidden = (analysisH == 0);
    _analysisSeparator.frame = CGRectMake(0, availableHeight - toolbarH - analysisH,
                                          self.view.bounds.size.width, 0.5);
    _analysisTextView.frame = CGRectMake(0, availableHeight - toolbarH - analysisH,
                                         self.view.bounds.size.width, analysisH);

    [self layoutImagePresentation];

    _toolbar.frame = CGRectMake(0, availableHeight - toolbarH,
                                self.view.bounds.size.width, toolbarH);
    [self layoutToolbarButtons];
    [self layoutImageEditingControls];
    [self layoutProcessingOverlay];
}

// A single image keeps the familiar aspect-fit preview.  Two to four
// images become an equal-sized grid: edit references before the edit is
// sent, and every returned variation together after it finishes.  Only
// images that actually arrived get a tile — no placeholder stands in
// for a variation that is still missing.
- (void)layoutImagePresentation {
    NSArray<UIImage *> *presentedImages = _variationResultImages.count > 1
        ? _variationResultImages : _editSourceImages;
    NSUInteger count = presentedImages.count;
    if (count == 0) return;

    CGFloat width = CGRectGetWidth(_scrollView.bounds);
    CGFloat height = CGRectGetHeight(_scrollView.bounds);
    if (count == 1) {
        CGSize imageSize = presentedImages.firstObject.size;
        if (imageSize.width <= 0 || imageSize.height <= 0) return;
        CGFloat scale = MIN(width / imageSize.width, height / imageSize.height);
        _imageCanvas.frame = CGRectMake(0, 0, imageSize.width * scale, imageSize.height * scale);
        _imageGridViews.firstObject.frame = _imageCanvas.bounds;
        _imageGridViews.firstObject.contentMode = UIViewContentModeScaleAspectFit;
    } else {
        _imageCanvas.frame = CGRectMake(0, 0, width, height);
        NSUInteger columns = 2;
        NSUInteger rows = (count + columns - 1) / columns;
        CGFloat gap = 4.0;
        CGFloat tileWidth = (width - gap * (columns - 1)) / columns;
        CGFloat tileHeight = (height - gap * (rows - 1)) / rows;
        for (NSUInteger index = 0; index < _imageGridViews.count; index++) {
            NSUInteger row = index / columns;
            NSUInteger column = index % columns;
            UIImageView *imageView = _imageGridViews[index];
            imageView.frame = CGRectMake(column * (tileWidth + gap), row * (tileHeight + gap),
                                         tileWidth, tileHeight);
            imageView.contentMode = UIViewContentModeScaleAspectFill;
            imageView.clipsToBounds = YES;
        }
    }
    _scrollView.contentSize = _imageCanvas.bounds.size;
    [self centerImageView];
}

// Keep the entire edit bar, including its text field, directly above the
// keyboard.  The intersection calculation also handles rotation and avoids
// moving the bar for a detached/floating keyboard that does not cover it.
- (void)keyboardWillChange:(NSNotification *)notification {
    CGRect keyboardFrame = [notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect keyboardInView = [self.view convertRect:keyboardFrame fromView:nil];
    CGRect coveredArea = CGRectIntersection(self.view.bounds, keyboardInView);
    BOOL keyboardTouchesBottom = !CGRectIsNull(coveredArea) &&
        CGRectGetMaxY(coveredArea) >= CGRectGetMaxY(self.view.bounds) - 0.5;
    _keyboardOverlap = keyboardTouchesBottom
        ? CGRectGetHeight(coveredArea) + EZKeyboardAccessoryHeight(self.view)
        : 0.0;

    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions curve =
        [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue] << 16;
    [UIView animateWithDuration:duration
                          delay:0
                        options:curve | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)setupToolbar {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _toolbar = [[UIVisualEffectView alloc] initWithEffect:blur];
    _toolbar.clipsToBounds = YES;

    // Top separator line
    UIView *line = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 9999, 0.5)];
    line.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
    line.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_toolbar.contentView addSubview:line];

    // Ask button — gold, prominent: a deep bronze gradient (the Slots
    // card's treatment in the drawer) with bright gold content.
    _askButton = [self makeButtonTitle:NSLocalizedString(@"EZGallery.AskQuestion", nil)
                                  icon:@"bubble.left.and.bubble.right.fill"
                           accentColor:[UIColor colorWithRed:0.38 green:0.28 blue:0.05 alpha:1.0]
                                  dark:YES];
    [_askButton addTarget:self action:@selector(askTapped) forControlEvents:UIControlEventTouchUpInside];
    [_toolbar.contentView addSubview:_askButton];

    // The gallery already opens directly into its edit composer. Surprise Me
    // replaces the old redundant Edit button with a context-aware suggestion.
    _surpriseButton = [self makeButtonTitle:NSLocalizedString(@"EZGallery.SurpriseMe", nil)
                                       icon:@"sparkles"
                                accentColor:[UIColor systemBlueColor]
                                       dark:NO];
    [_surpriseButton addTarget:self action:@selector(surpriseMeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_toolbar.contentView addSubview:_surpriseButton];

    _useInGameButton = [self makeButtonTitle:NSLocalizedString(@"EZGallery.UseInVideoGame", nil)
                                         icon:@"gamecontroller.fill"
                                  accentColor:[UIColor systemPurpleColor]
                                         dark:NO];
    [_useInGameButton addTarget:self action:@selector(useInVideoGameTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [_toolbar.contentView addSubview:_useInGameButton];

    [self.view addSubview:_toolbar];

    [self layoutToolbarButtons];
}

- (void)layoutToolbarButtons {
    CGFloat pad  = 16;
    CGFloat btnH = 62;   // icon over a two-line title needs the room; at 56 the taller glyphs clipped at the top
    // The prompt field grows as the user writes. Keep the action row below it
    // instead of at a fixed y-position, which previously caused long prompts
    // to paint underneath the buttons while the keyboard was visible.
    CGFloat y    = 14.0 + [self editPromptHeight] + 18.0;
    CGFloat W    = self.view.bounds.size.width;
    if (W == 0) W = UIScreen.mainScreen.bounds.size.width;

    CGFloat buttonW = (W - pad * 2 - 16) / 3.0;
    _askButton.frame       = CGRectMake(pad, y, buttonW, btnH);
    _surpriseButton.frame  = CGRectMake(pad + buttonW + 8, y, buttonW, btnH);
    _useInGameButton.frame = CGRectMake(pad + (buttonW + 8) * 2, y, buttonW, btnH);
    [self ez_alignGradientOfButton:_askButton];
    [self ez_alignGradientOfButton:_surpriseButton];
    [self ez_alignGradientOfButton:_useInGameButton];
}

#pragma mark - AI Image Editing

- (void)setupImageEditingControls {
    UIView *promptContainer = [[UIView alloc] init];
    promptContainer.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    promptContainer.layer.cornerRadius = 18.0;
    promptContainer.layer.borderWidth = 1.0;
    promptContainer.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.11].CGColor;
    promptContainer.clipsToBounds = YES;
    [_toolbar.contentView addSubview:promptContainer];

    _editPromptField = [[UITextView alloc] init];
    EZInstallKeyboardDoneBar(_editPromptField);
    _editPromptField.backgroundColor = [UIColor clearColor];
    _editPromptField.textColor = [UIColor whiteColor];
    _editPromptField.tintColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    _editPromptField.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    _editPromptField.returnKeyType = UIReturnKeyDefault;
    _editPromptField.delegate = (id<UITextViewDelegate>)self;
    _editPromptField.textContainerInset = UIEdgeInsetsMake(8, 0, 8, 0);
    _editPromptField.textContainer.lineFragmentPadding = 0;
    _editPromptField.textContainer.maximumNumberOfLines = 0;
    _editPromptField.textContainer.lineBreakMode = NSLineBreakByWordWrapping;
    _editPromptField.showsVerticalScrollIndicator = YES;
    _editPromptField.alwaysBounceVertical = NO;
    [promptContainer addSubview:_editPromptField];

    _editPromptPlaceholderLabel = [[UILabel alloc] init];
    _editPromptPlaceholderLabel.adjustsFontSizeToFitWidth = YES;
    _editPromptPlaceholderLabel.minimumScaleFactor = 0.5;
    _editPromptPlaceholderLabel.text = NSLocalizedString(@"EZGallery.EditPromptPlaceholder", nil);
    _editPromptPlaceholderLabel.textColor = [UIColor colorWithWhite:0.72 alpha:0.70];
    _editPromptPlaceholderLabel.font = _editPromptField.font;
    _editPromptPlaceholderLabel.numberOfLines = 0;
    _editPromptPlaceholderLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _editPromptPlaceholderLabel.userInteractionEnabled = NO;
    [promptContainer addSubview:_editPromptPlaceholderLabel];

    _addImageButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _addImageButton.tintColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    _addImageButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    _addImageButton.layer.cornerRadius = 18.0;
    UIImageSymbolConfiguration *addConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightBold];
    [_addImageButton setImage:[UIImage systemImageNamed:@"plus" withConfiguration:addConfig]
                       forState:UIControlStateNormal];
    [_addImageButton addTarget:self action:@selector(addEditImageTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [promptContainer addSubview:_addImageButton];

    _sourceCountLabel = [[UILabel alloc] init];
    _sourceCountLabel.adjustsFontSizeToFitWidth = YES;
    _sourceCountLabel.minimumScaleFactor = 0.5;
    _sourceCountLabel.backgroundColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    _sourceCountLabel.textColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:1.0];
    _sourceCountLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightBold];
    _sourceCountLabel.textAlignment = NSTextAlignmentCenter;
    _sourceCountLabel.layer.cornerRadius = 8.0;
    _sourceCountLabel.clipsToBounds = YES;
    _sourceCountLabel.hidden = YES;
    [promptContainer addSubview:_sourceCountLabel];

    _sendEditButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _sendEditButton.backgroundColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    _sendEditButton.tintColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:1.0];
    _sendEditButton.layer.cornerRadius = 28.0;
    _sendEditButton.layer.shadowColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0].CGColor;
    _sendEditButton.layer.shadowOpacity = 0.30;
    _sendEditButton.layer.shadowRadius = 10.0;
    _sendEditButton.layer.shadowOffset = CGSizeMake(0, 4);
    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightBold];
    UIImage *sendImage = [UIImage systemImageNamed:@"arrow.up"
                                 withConfiguration:symbolConfig];
    [_sendEditButton setImage:sendImage forState:UIControlStateNormal];
    [_sendEditButton addTarget:self
                        action:@selector(sendImageEditTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [_toolbar.contentView addSubview:_sendEditButton];

    _editSpinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _editSpinner.color = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:1.0];
    _editSpinner.hidesWhenStopped = YES;
    [_sendEditButton addSubview:_editSpinner];

    _editErrorLabel = [[UILabel alloc] init];
    _editErrorLabel.adjustsFontSizeToFitWidth = YES;
    _editErrorLabel.minimumScaleFactor = 0.5;
    _editErrorLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    _editErrorLabel.textColor = [UIColor systemOrangeColor];
    _editErrorLabel.textAlignment = NSTextAlignmentCenter;
    _editErrorLabel.numberOfLines = 1;
    _editErrorLabel.hidden = YES;
    [_toolbar.contentView addSubview:_editErrorLabel];
}

- (void)layoutImageEditingControls {
    if (!_editPromptField || !_sendEditButton) return;

    CGFloat pad = 16.0;
    CGFloat y = 14.0;
    CGFloat fieldHeight = [self editPromptHeight];
    CGFloat sendSize = 56.0;
    CGFloat width = _toolbar.contentView.bounds.size.width;
    if (width <= 0) width = self.view.bounds.size.width;

    _sendEditButton.frame = CGRectMake(width - pad - sendSize, y + (fieldHeight - sendSize) / 2.0, sendSize, sendSize);
    _editSpinner.center = CGPointMake(CGRectGetMidX(_sendEditButton.bounds),
                                      CGRectGetMidY(_sendEditButton.bounds));

    UIView *promptContainer = _editPromptField.superview;
    promptContainer.frame = CGRectMake(pad, y, width - (pad * 2.0) - sendSize - 10.0, fieldHeight);
    _addImageButton.frame = CGRectMake(8.0, 10.0, 36.0, 36.0);
    _sourceCountLabel.frame = CGRectMake(33.0, 5.0, 16.0, 16.0);
    _sourceCountLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)_editSourceImages.count];
    _sourceCountLabel.hidden = _editSourceImages.count < 2;
    _addImageButton.alpha = _editSourceImages.count >= kMaxImageEditSources ? 0.40 : 1.0;
    _editPromptField.frame = CGRectMake(54.0, 0.0,
                                        MAX(0.0, CGRectGetWidth(promptContainer.bounds) - 70.0),
                                        CGRectGetHeight(promptContainer.bounds));
    _editPromptPlaceholderLabel.frame = CGRectMake(54.0, 8.0,
        MAX(0.0, CGRectGetWidth(promptContainer.bounds) - 70.0), fieldHeight - 16.0);
    _editPromptPlaceholderLabel.hidden = _editPromptField.text.length > 0;
    _editErrorLabel.frame = CGRectMake(pad, y + fieldHeight + 2.0, width - pad * 2.0, 14.0);
}

- (CGFloat)editPromptHeight {
    CGFloat width = MAX(120.0, self.view.bounds.size.width - 16.0 * 2.0 - 56.0 - 10.0 - 54.0 - 16.0);
    CGSize measured = [_editPromptField sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    // Give full Surprise Me prompts room to read in the composer. Exceptionally
    // long prompts remain intact and scroll inside the UITextView rather than
    // being shortened with an ellipsis.
    // Keep a real, tappable image viewport even for a very long prompt.  The
    // UITextView scrolls its content once it reaches this cap, rather than
    // growing the composer up underneath the navigation controls.
    CGFloat usableHeight = self.view.bounds.size.height - _keyboardOverlap -
        self.view.safeAreaInsets.top - self.view.safeAreaInsets.bottom;
    CGFloat maximumForImageViewport = usableHeight - 308.0; // toolbar + 180pt image viewport
    CGFloat maximumHeight = MIN(180.0, MAX(56.0, maximumForImageViewport));
    return MIN(maximumHeight, MAX(56.0, ceil(measured.height)));
}

- (void)textViewDidChange:(UITextView *)textView {
    _editPromptPlaceholderLabel.hidden = textView.text.length > 0;
    [self.view setNeedsLayout];
}

// Rebuilds the tile views so _imageGridViews always matches the images
// layoutImagePresentation is presenting.  The first tile stays
// _imageView, the single-photo preview.
- (void)rebuildImageGridViewsForImages:(NSArray<UIImage *> *)images {
    while (_imageGridViews.count > 1) {
        UIImageView *extra = _imageGridViews.lastObject;
        [extra removeFromSuperview];
        [_imageGridViews removeLastObject];
    }
    _imageView.image = images.firstObject;
    _imageView.tag = 0;
    for (NSUInteger index = 1; index < images.count; index++) {
        UIImageView *imageView = [[UIImageView alloc] initWithImage:images[index]];
        imageView.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
        imageView.clipsToBounds = YES;
        imageView.tag = (NSInteger)index;
        [_imageCanvas addSubview:imageView];
        [_imageGridViews addObject:imageView];
    }
    // Tapping a variation tile selects that variation as the current
    // photo (single preview, edit source, share/delete target).  Only
    // result tiles are tappable; reference tiles keep zoom gestures.
    BOOL tappable = _variationResultImages.count > 1;
    for (UIImageView *imageView in _imageGridViews) {
        imageView.userInteractionEnabled = tappable;
        for (UIGestureRecognizer *recognizer in
             [imageView.gestureRecognizers copy]) {
            [imageView removeGestureRecognizer:recognizer];
        }
        if (tappable) {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                initWithTarget:self action:@selector(variationTileTapped:)];
            if (_doubleTapRecognizer) {
                [tap requireGestureRecognizerToFail:_doubleTapRecognizer];
            }
            [imageView addGestureRecognizer:tap];
        }
    }
}

- (void)clearVariationResults {
    _variationResultImages = nil;
    _variationResultPaths = nil;
}

- (void)variationTileTapped:(UITapGestureRecognizer *)tap {
    if (_isEditingImage) return;
    NSInteger index = tap.view.tag;
    if (index < 0 || index >= (NSInteger)_variationResultPaths.count) return;
    NSString *path = _variationResultPaths[(NSUInteger)index];
    NSUInteger galleryIndex = [self.galleryFilePaths indexOfObject:path];
    if (galleryIndex == NSNotFound) return;
    [self showPhotoAtGalleryIndex:galleryIndex animated:YES];
}

- (void)addEditImageTapped {
    if (_isEditingImage || _editSourceImages.count >= kMaxImageEditSources) return;
    __weak typeof(self) weakSelf = self;
    EZPresentPhotoSourcePicker(self, ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
        configuration.filter = [PHPickerFilter imagesFilter];
        configuration.selectionLimit = kMaxImageEditSources - self->_editSourceImages.count;
        PHPickerViewController *picker = [[PHPickerViewController alloc]
            initWithConfiguration:configuration];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }, ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
        picker.delegate = self;
        picker.allowsMultipleSelection = YES;
        [self presentViewController:picker animated:YES completion:nil];
    }, ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        EZPhotoGalleryViewController *gallery = [EZPhotoGalleryViewController new];
        gallery.onSelectImage = ^(UIImage *image) { [self addPickedEditImage:image]; };
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:gallery];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [self presentViewController:nav animated:YES completion:nil];
    });
}

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    for (PHPickerResult *result in results) {
        if (![result.itemProvider canLoadObjectOfClass:[UIImage class]]) continue;
        [result.itemProvider loadObjectOfClass:[UIImage class]
                           completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
            UIImage *image = [object isKindOfClass:[UIImage class]] ? object : nil;
            if (!image || error) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self addPickedEditImage:image];
            });
        }];
    }
}

- (void)addPickedEditImage:(UIImage *)image {
    if (!image || _isEditingImage || _editSourceImages.count >= kMaxImageEditSources) return;
    if (_variationResultImages.count > 1) {
        [self clearVariationResults];
        [self rebuildImageGridViewsForImages:_editSourceImages];
    }
    [_editSourceImages addObject:image];
    UIImageView *imageView = [[UIImageView alloc] initWithImage:image];
    imageView.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    imageView.clipsToBounds = YES;
    [_imageCanvas addSubview:imageView];
    [_imageGridViews addObject:imageView];

    [_scrollView setZoomScale:1.0 animated:NO];
    [UIView transitionWithView:_imageCanvas duration:0.28
                       options:UIViewAnimationOptionTransitionCrossDissolve |
                               UIViewAnimationOptionCurveEaseInOut
                    animations:^{
        [self layoutImagePresentation];
        [self layoutImageEditingControls];
    }
                    completion:nil];
}

- (void)resetEditSourcesToCurrentPhoto {
    if (!self.image) return;
    [self clearVariationResults];
    [_editSourceImages removeAllObjects];
    [_editSourceImages addObject:self.image];
    [_editSourcePaths removeAllObjects];
    if (self.filePath.length) [_editSourcePaths addObject:self.filePath];
    [self rebuildImageGridViewsForImages:@[self.image]];
    [_scrollView setZoomScale:1.0 animated:NO];
}

- (NSArray<NSString *> *)surpriseReferencePathsForTags:(NSArray<NSString *> *)wantedTags
                                                 maximum:(NSUInteger)maximum
                                         manifestEntries:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)manifestEntries {
    if (wantedTags.count == 0 || maximum == 0) return @[];
    NSMutableArray<NSString *> *matches = [NSMutableArray array];
    NSMutableArray<NSString *> *nonRecentMatches = [NSMutableArray array];
    for (NSString *candidatePath in self.galleryFilePaths) {
        if ([candidatePath isEqualToString:self.filePath]) continue;
        NSDictionary *entry = manifestEntries[candidatePath];
        if (![entry[@"status"] isEqualToString:@"complete"]) continue;
        NSArray *tags = [entry[@"tags"] isKindOfClass:[NSArray class]] ? entry[@"tags"] : @[];
        if (!EZGalleryTagsIntersect(tags, wantedTags)) continue;
        [matches addObject:candidatePath];
        if (![_lastSurpriseReferencePaths containsObject:candidatePath]) {
            [nonRecentMatches addObject:candidatePath];
        }
    }
    NSMutableArray<NSString *> *selectionPool =
        (nonRecentMatches.count > 0 ? nonRecentMatches : matches).mutableCopy;
    // Gallery paths are newest-first. Shuffle instead of taking the first
    // match so one newly generated asset cannot dominate every surprise.
    for (NSInteger index = (NSInteger)selectionPool.count - 1; index > 0; index--) {
        NSUInteger swapIndex = arc4random_uniform((u_int32_t)(index + 1));
        [selectionPool exchangeObjectAtIndex:(NSUInteger)index withObjectAtIndex:swapIndex];
    }
    if (selectionPool.count > maximum) {
        return [selectionPool subarrayWithRange:NSMakeRange(0, maximum)];
    }
    return selectionPool;
}

// Each group describes the role a separate reference image must fill. This is
// deliberately driven by the gallery analysis tags rather than file order, so
// a four-image prompt gets (for example) a character, a setting, and a prop
// instead of three arbitrary recent photos.
- (NSArray<NSString *> *)surpriseReferencePathsForTagGroups:(NSArray<NSArray<NSString *> *> *)tagGroups
                                              manifestEntries:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)manifestEntries {
    if (tagGroups.count == 0) return @[];

    NSMutableArray<NSString *> *references = [NSMutableArray arrayWithCapacity:tagGroups.count];
    for (NSArray<NSString *> *wantedTags in tagGroups) {
        if (wantedTags.count == 0) return @[];
        NSMutableArray<NSString *> *matches = [NSMutableArray array];
        NSMutableArray<NSString *> *nonRecentMatches = [NSMutableArray array];
        for (NSString *candidatePath in self.galleryFilePaths) {
            if ([candidatePath isEqualToString:self.filePath] ||
                [references containsObject:candidatePath]) continue;
            NSDictionary *entry = manifestEntries[candidatePath];
            if (![entry[@"status"] isEqualToString:@"complete"]) continue;
            NSArray *tags = [entry[@"tags"] isKindOfClass:[NSArray class]] ? entry[@"tags"] : @[];
            if (!EZGalleryTagsIntersect(tags, wantedTags)) continue;
            [matches addObject:candidatePath];
            if (![_lastSurpriseReferencePaths containsObject:candidatePath]) {
                [nonRecentMatches addObject:candidatePath];
            }
        }
        NSMutableArray<NSString *> *selectionPool =
            (nonRecentMatches.count > 0 ? nonRecentMatches : matches).mutableCopy;
        if (selectionPool.count == 0) return @[];
        for (NSInteger index = (NSInteger)selectionPool.count - 1; index > 0; index--) {
            NSUInteger swapIndex = arc4random_uniform((u_int32_t)(index + 1));
            [selectionPool exchangeObjectAtIndex:(NSUInteger)index withObjectAtIndex:swapIndex];
        }
        [references addObject:selectionPool.firstObject];
    }
    return references;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    for (NSURL *url in urls) {
        if (_editSourceImages.count >= kMaxImageEditSources) break;
        BOOL accessed = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (accessed) [url stopAccessingSecurityScopedResource];
        UIImage *image = [UIImage imageWithData:data];
        if (image) [self addPickedEditImage:image];
    }
}

- (void)surpriseMeTapped {
    if (_isEditingImage || !self.image) return;
    EZPhotoGalleryAnalysisService *analysis = [EZPhotoGalleryAnalysisService sharedService];
    NSMutableArray<NSString *> *manifestPaths = [self.galleryFilePaths mutableCopy] ?: [NSMutableArray array];
    if (self.filePath.length && ![manifestPaths containsObject:self.filePath]) {
        [manifestPaths addObject:self.filePath];
    }
    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *manifestEntries =
        [analysis manifestEntriesForPaths:manifestPaths];
    NSDictionary *currentEntry = manifestEntries[self.filePath];
    NSArray<NSString *> *currentTags = [currentEntry[@"tags"] isKindOfClass:[NSArray class]]
        ? currentEntry[@"tags"] : @[];

    NSMutableArray<NSDictionary *> *options = [NSMutableArray array];
    for (NSDictionary *recipe in EZGallerySurpriseRecipes()) {
        NSArray<NSString *> *primaryTags = recipe[@"primary_tags"] ?: @[];
        if (primaryTags.count > 0 && !EZGalleryTagsIntersect(currentTags, primaryTags)) continue;
        NSArray<NSArray<NSString *> *> *referenceTagGroups = recipe[@"reference_tag_groups"];
        NSArray<NSString *> *references;
        if (referenceTagGroups.count > 0) {
            references = [self surpriseReferencePathsForTagGroups:referenceTagGroups
                                                    manifestEntries:manifestEntries];
            if (references.count != referenceTagGroups.count) continue;
        } else {
            NSUInteger referenceCount = [recipe[@"reference_count"] unsignedIntegerValue];
            references = [self surpriseReferencePathsForTags:recipe[@"reference_tags"]
                                                      maximum:referenceCount
                                              manifestEntries:manifestEntries];
            if (referenceCount > references.count) continue;
        }
        NSMutableDictionary *option = [recipe mutableCopy];
        option[@"references"] = references;
        [options addObject:option];
    }
    // A new/unanalysed photo still gets a useful suggestion; it just will not
    // request another gallery image until the manifest identifies a good fit.
    if (options.count == 0) {
        for (NSDictionary *recipe in EZGallerySurpriseRecipes()) {
            if ([recipe[@"primary_tags"] count] == 0) {
                NSMutableDictionary *fallback = [recipe mutableCopy];
                fallback[@"references"] = @[];
                [options addObject:fallback];
                break;
            }
        }
    }
    if (options.count == 0) return;

    NSDictionary *choice = options[arc4random_uniform((u_int32_t)options.count)];
    [self resetEditSourcesToCurrentPhoto];
    for (NSString *referencePath in choice[@"references"]) {
        UIImage *reference = [UIImage imageWithContentsOfFile:referencePath];
        if (reference) [self addPickedEditImage:reference];
    }
    _lastSurpriseReferencePaths = [choice[@"references"] copy] ?: @[];
    _editPromptField.text = choice[@"prompt"];
    [_editPromptField scrollRangeToVisible:NSMakeRange(0, 0)];
    _editPromptPlaceholderLabel.hidden = YES;
    _editErrorLabel.hidden = YES;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.18 animations:^{
        self->_editPromptField.superview.transform = CGAffineTransformMakeScale(1.02, 1.02);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.18 animations:^{
            self->_editPromptField.superview.transform = CGAffineTransformIdentity;
        }];
    }];
}

- (void)sendImageEditTapped {
    if (_isEditingImage && !_isRetryingImageEdit) return;

    NSString *prompt = [_editPromptField.text
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (prompt.length == 0) {
        [self showImageEditError:@"Please describe the change you want to make."];
        [_editPromptField becomeFirstResponder];
        return;
    }

    _editErrorLabel.hidden = YES;
    if (!_isRetryingImageEdit && _variationResultImages.count > 1) {
        [self clearVariationResults];
        [self rebuildImageGridViewsForImages:_editSourceImages];
        [self.view setNeedsLayout];
    }
    if (!_isRetryingImageEdit) {
        _imageEditRetryCount = 0;
        _lastImageEditFailureWasTransient = NO;
        _lastImageEditFailureRefunded = NO;
        // After a resume deadline the server job may still finish;
        // reusing its id makes a re-tap return that job instead of
        // paying for a second one. Fresh id otherwise.
        if (!_lastImageEditResumeDeadline || !_imageEditClientRequestID.length) {
            _imageEditClientRequestID = [NSUUID UUID].UUIDString;
        }
        _lastImageEditResumeDeadline = NO;
        _imageEditUsageAuthorized = NO;
        _imageEditUsageLogPending = NO;
    }
    _isRetryingImageEdit = NO;

    NSString *accessToken = [EZAuthManager shared].accessToken;
    if (accessToken.length == 0) {
        [self showImageEditError:@"Please sign in before editing an image."];
        return;
    }

    // PNG-encoding up to four 2048px sources (plus the composite) on the
    // main thread froze the editor for seconds. Encode once on a
    // background queue, cache against the exact source set, then
    // re-enter; the entitlement pass and retries reuse the cache.
    NSArray<UIImage *> *payloadSources = [_editSourceImages copy];
    BOOL payloadsReady = _preparedImagePayloads.count > 0 &&
        [_preparedPayloadSources isEqualToArray:payloadSources];
    if (!payloadsReady) {
        [_editPromptField resignFirstResponder];
        [self setImageEditing:YES];
        [self startProcessingAnimation];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray<NSData *> *sourceData = [NSMutableArray array];
            for (UIImage *sourceImage in payloadSources) {
                NSData *imageData = [weakSelf PNGDataForImage:sourceImage];
                if (imageData.length > 0) [sourceData addObject:imageData];
            }
            NSData *compositeData = nil;
            if (payloadSources.count > 1) {
                // Composite needs the source list; rebuild it from the
                // snapshot rather than touching main-thread state here.
                UIImage *composite = [weakSelf compositeImageForSources:payloadSources];
                compositeData = [weakSelf PNGDataForImage:composite];
                if (compositeData.length == 0) compositeData = nil;
            }
            // Four 2048px PNGs plus the composite can blow past 25 MB
            // combined (base64 included) and OOM the server. When the
            // total exceeds the budget, compress the whole set to JPEG
            // under it — same preparer/budgeting the chat path uses.
            // Under budget, the PNGs ship untouched.
            NSMutableArray<NSData *> *payloadData = [sourceData mutableCopy];
            if (compositeData) {
                [payloadData addObject:compositeData];
            } else if (sourceData.firstObject) {
                // No composite: the request body sends the first source
                // twice (image_b64 for older deployments, plus
                // images_b64), so budget for both copies. Counting it
                // once let a single large PNG pass under the budget and
                // ship at roughly twice it.
                [payloadData addObject:sourceData.firstObject];
            }
            NSUInteger totalBytes = 0;
            for (NSData *data in payloadData) totalBytes += data.length;
            if (totalBytes > kMaxImageEditPayloadBytes && payloadData.count > 0) {
                NSMutableArray<NSString *> *extensions =
                    [NSMutableArray arrayWithCapacity:payloadData.count];
                for (NSUInteger i = 0; i < payloadData.count; i++) {
                    [extensions addObject:@"png"];
                }
                NSUInteger budget = kMaxImageEditPayloadBytes;
                while (budget >= 1024 * 1024) {
                    NSArray<NSDictionary<NSString *, id> *> *prepared =
                        [EZImageAttachmentPreparer preparedImagesFromData:payloadData
                                                               extensions:extensions
                                                    maximumTotalByteCount:budget
                                                                    error:nil];
                    if (prepared.count != payloadData.count) break;
                    NSMutableArray<NSData *> *compressed =
                        [NSMutableArray arrayWithCapacity:prepared.count];
                    NSUInteger compressedTotal = 0;
                    for (NSDictionary<NSString *, id> *item in prepared) {
                        NSData *data = item[@"data"];
                        [compressed addObject:data ?: [NSData data]];
                        compressedTotal += data.length;
                    }
                    payloadData = compressed;
                    if (compressedTotal <= kMaxImageEditPayloadBytes) break;
                    budget /= 2;
                }
            }
            NSMutableArray<NSString *> *encoded = [NSMutableArray array];
            NSUInteger sourceCount = MIN(sourceData.count, payloadData.count);
            for (NSUInteger i = 0; i < sourceCount; i++) {
                if (payloadData[i].length > 0) {
                    [encoded addObject:[payloadData[i] base64EncodedStringWithOptions:0]];
                }
            }
            NSString *compatibility = nil;
            if (payloadData.count > sourceData.count &&
                payloadData.lastObject.length > 0) {
                compatibility = [payloadData.lastObject base64EncodedStringWithOptions:0];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                if (!self || !self->_isEditingImage) return;
                if (encoded.count == 0) {
                    [self setImageEditing:NO];
                    [self stopProcessingAnimationWithCompletion:nil];
                    [self showImageEditError:@"The selected photo could not be prepared for editing."];
                    return;
                }
                self->_preparedPayloadSources = payloadSources;
                self->_preparedImagePayloads = [encoded copy];
                self->_preparedCompatibilityPayload = compatibility;
                self->_isRetryingImageEdit = YES;
                [self sendImageEditTapped];
            });
        });
        return;
    }
    NSArray<NSString *> *imagePayloads = _preparedImagePayloads;

    // This editor posts directly to ez-image, so it needs its own entitlement
    // preflight (the chat path normally does this before calling an image API).
    // The approved usage log is reused by automatic network retries.
    if (!_imageEditUsageAuthorized) {
        NSUserDefaults *billingDefaults = [NSUserDefaults standardUserDefaults];
        // Gallery edits should be predictable and available to every user by
        // default. "auto" is a server-side premium-quality choice; Medium is
        // the intended baseline until someone explicitly selects another tier.
        NSString *billingQuality = [billingDefaults stringForKey:@"imgQuality"] ?: @"medium";
        NSString *billingSize = [billingDefaults stringForKey:@"imgSize"] ?: @"1024x1024";
        NSInteger billingN = [billingDefaults integerForKey:@"imgVariations"];
        if (billingN < 1 || billingN > 4) billingN = 1;
        EZFeature feature = [billingQuality isEqualToString:@"high"] ? EZFeatureImageHigh :
                            [billingQuality isEqualToString:@"low"] ? EZFeatureImageLow : EZFeatureImageMedium;
        NSInteger quantity = (NSInteger)ceil(billingN * ([billingSize isEqualToString:@"1024x1024"] ? 1.0 : 1.25));
        [_editPromptField resignFirstResponder];
        [self setImageEditing:YES];
        [self startProcessingAnimation];
        __weak typeof(self) weakSelf = self;
        [[EZEntitlementManager shared] checkEntitlementForFeature:feature
                                                         quantity:quantity
                                                           prompt:prompt
                                                            model:@"gpt-image-2.5-sunburst"
                                                         quality:billingQuality
                                                            size:billingSize
                                                          isEdit:YES
                                                       completion:^(BOOL allowed, NSInteger balance, NSString *reason) {
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                if (!self || !self->_isEditingImage) return;
                if (!allowed) {
                    [self setImageEditing:NO];
                    [self stopProcessingAnimationWithCompletion:nil];
                    if ([EZEntitlementManager isSubscriptionRequiredServerCode:reason]) {
                        [self presentGalleryImageQualityPaywall];
                    } else if ([self isGalleryImageEditInsufficientCoinsValue:reason]) {
                        [self presentGalleryImageEditCoinStore];
                    } else {
                        [self showImageEditError:reason.length ? reason : @"Image edit is not available right now."];
                    }
                    return;
                }
                self->_imageEditUsageAuthorized = YES;
                self->_imageEditUsageLogPending = YES;
                self->_isRetryingImageEdit = YES;
                [self sendImageEditTapped];
            });
        }];
        return;
    }

    [_editPromptField resignFirstResponder];
    // Freeze the selected asset identity before the asynchronous request so a
    // completion can only create a sibling file, never replace that source.
    _editSourceFilePath = [self.filePath copy];
    [self setImageEditing:YES];
    [self startProcessingAnimation];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // Gallery edits use the precision image-editing model regardless of the
    // chat screen's active model.
    NSString *model = @"gpt-image-2.5-sunburst";

    NSInteger variationCount = [defaults integerForKey:@"imgVariations"];
    if (variationCount < 1 || variationCount > 4) variationCount = 1;
    NSString *size = [defaults stringForKey:@"imgSize"] ?: @"1024x1024";
    NSString *quality = [defaults stringForKey:@"imgQuality"] ?: @"medium";
    NSString *format = [defaults stringForKey:@"imgFormat"] ?: @"png";
    // Edits are stills — GIF is generate-only, and this editor's model
    // can't produce it. A GIF left selected in Image Settings must not
    // leak into an edit request and fail at the server.
    if ([format isEqualToString:@"gif"]) format = @"png";
    NSString *background = [defaults stringForKey:@"imgBackground"] ?: @"auto";
    NSString *moderation = [defaults stringForKey:@"imgModeration"] ?: @"low";
    // Older deployments of ez-image accept a single `image_b64` value. Send a
    // labelled-free composite there so every selected reference is still seen,
    // while newer deployments can use the individual source array directly.
    NSString *compatibilityPayload = _preparedCompatibilityPayload.length
        ? _preparedCompatibilityPayload : imagePayloads.firstObject;
    if (!_imageEditClientRequestID.length) {
        _imageEditClientRequestID = [NSUUID UUID].UUIDString;
    }
    NSDictionary *body = @{
        @"action": @"edit", @"model": model, @"prompt": prompt,
        @"client_request_id": _imageEditClientRequestID,
        @"image_b64": compatibilityPayload, @"images_b64": imagePayloads,
        @"n": @(variationCount), @"size": size, @"quality": quality,
        @"output_format": format, @"background": background, @"moderation": moderation,
    };
    // Streaming is n=1 only (partial previews of the single result).
    // Variations go as one non-streaming request that returns every
    // image together — never a fan-out of per-variation streams.
    NSMutableDictionary *requestBody = [body mutableCopy];
    if (variationCount == 1) {
        requestBody[@"stream"] = @YES;
        requestBody[@"partial_images"] = @1;
    }
    __weak typeof(self) weakSelf = self;
    [self startGalleryImageEditStreamWithToken:accessToken body:requestBody retryCount:0
        event:^(NSDictionary *event) {
            __strong typeof(weakSelf) self = weakSelf;
            [self handleImageEditStreamEvent:event];
        }
        completion:^(NSDictionary *result, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self->_imageEditStream = nil;

            NSInteger httpStatus = [error.userInfo[@"HTTPStatus"] integerValue];
            if (httpStatus == 0) httpStatus = [result[@"HTTPStatus"] integerValue];
            // Transport interruptions and still_pending resume inside the
            // shared stream layer by polling status with the same
            // client_request_id; a payload with a terminal code (refunded,
            // resume deadline, any server code) is never blindly re-run.
            NSString *resultCode = [result[@"code"] isKindOfClass:[NSString class]]
                ? result[@"code"] : nil;
            self->_lastImageEditResumeDeadline =
                [resultCode isEqualToString:@"resume_deadline"] ||
                [resultCode isEqualToString:@"image_interrupted"];
            id refundedValue = result[@"refunded"];
            id coinsRefundedValue = result[@"coins_refunded"];
            self->_lastImageEditFailureRefunded =
                ([refundedValue respondsToSelector:@selector(boolValue)] &&
                 [refundedValue boolValue]) ||
                ([coinsRefundedValue respondsToSelector:@selector(integerValue)] &&
                 [coinsRefundedValue integerValue] > 0);
            BOOL terminalPayload = resultCode.length > 0 ||
                                   self->_lastImageEditFailureRefunded;
            self->_lastImageEditFailureWasTransient = !terminalPayload && (
                httpStatus == 408 || httpStatus == 429 || httpStatus >= 500 ||
                ([error.domain isEqualToString:NSURLErrorDomain] && (
                    error.code == NSURLErrorTimedOut ||
                    error.code == NSURLErrorNetworkConnectionLost ||
                    error.code == NSURLErrorNotConnectedToInternet ||
                    error.code == NSURLErrorCannotConnectToHost ||
                    error.code == NSURLErrorCannotFindHost ||
                    error.code == NSURLErrorDNSLookupFailed ||
                    error.code == NSURLErrorResourceUnavailable ||
                    error.code == NSURLErrorSecureConnectionFailed ||
                    error.code == NSURLErrorDataNotAllowed ||
                    error.code == NSURLErrorBadServerResponse)));
            id earlyErrorValue = result[@"error"];
            // A refunded failure that merely mentions insufficient
            // coins is not a denial: it belongs to the refunded path
            // below (balance refresh + undelivered sweep), not the store.
            BOOL insufficientCoins = !self->_lastImageEditFailureRefunded &&
                (httpStatus == 402 ||
                [self isGalleryImageEditInsufficientCoinsValue:resultCode] ||
                [self isGalleryImageEditInsufficientCoinsValue:earlyErrorValue] ||
                [self isGalleryImageEditInsufficientCoinsValue:result[@"reason"]]);
            if (insufficientCoins) {
                // The balance can change between the entitlement preflight
                // and ez-image charging the edit. Treat that denial the
                // same as a preflight denial: settle the edit, keep the
                // prompt in place, and open the coin store instead of
                // leaving only an error label with no next step.
                id deniedBalance = result[@"balance"];
                if ([deniedBalance isKindOfClass:NSNumber.class] ||
                    [deniedBalance isKindOfClass:NSString.class]) {
                    [[EZEntitlementManager shared]
                        applyKnownBalance:[deniedBalance integerValue]];
                }
                if (self->_imageEditUsageLogPending) {
                    [[EZEntitlementManager shared]
                        completeUsageLogWithImagesReturned:0
                                                 errorText:@"insufficient_coins"];
                    self->_imageEditUsageLogPending = NO;
                }
                self->_imageEditClientRequestID = nil;
                [self setImageEditing:NO];
                [self stopProcessingAnimationWithCompletion:nil];
                [self presentGalleryImageEditCoinStore];
                return;
            }
            if (error) {
                // Friendly localized copy only; the raw transport
                // description never reaches the error label.
                [self finishImageEditWithImages:nil
                    error:NSLocalizedString(@"EZImageGen.Failed", nil)];
                return;
            }

            id errorValue = result[@"error"];
            if (errorValue && errorValue != [NSNull null]) {
                if ([EZEntitlementManager isSubscriptionRequiredServerCode:resultCode] ||
                    [EZEntitlementManager isSubscriptionRequiredServerCode:
                        [errorValue isKindOfClass:[NSString class]] ? errorValue : nil] ||
                    [EZEntitlementManager isSubscriptionRequiredServerCode:
                        [result[@"reason"] isKindOfClass:[NSString class]] ? result[@"reason"] : nil]) {
                    // 403 subscription_required_high_quality: terminal,
                    // never retried. Settle the edit state, then paywall.
                    id deniedBalance = result[@"balance"];
                    if ([deniedBalance isKindOfClass:NSNumber.class] ||
                        [deniedBalance isKindOfClass:NSString.class]) {
                        [[EZEntitlementManager shared]
                            applyKnownBalance:[deniedBalance integerValue]];
                    }
                    if (self->_imageEditUsageLogPending) {
                        [[EZEntitlementManager shared]
                            completeUsageLogWithImagesReturned:0
                                                     errorText:@"subscription_required_high_quality"];
                        self->_imageEditUsageLogPending = NO;
                    }
                    self->_imageEditClientRequestID = nil;
                    [self setImageEditing:NO];
                    [self stopProcessingAnimationWithCompletion:nil];
                    [self presentGalleryImageQualityPaywall];
                } else if (self->_lastImageEditResumeDeadline) {
                    [self finishImageEditWithImages:nil error:
                        NSLocalizedString(@"EZImageGen.StillCreatingCheckGallery", nil)];
                } else if (self->_lastImageEditFailureRefunded) {
                    id refundBalance = result[@"balance"];
                    if (refundBalance && refundBalance != [NSNull null]) {
                        [[EZEntitlementManager shared]
                            applyKnownBalance:[refundBalance integerValue]];
                    }
                    [self finishImageEditWithImages:nil error:
                        NSLocalizedString(@"EZImageGen.FailedRefunded", nil)];
                } else {
                    [self finishImageEditWithImages:nil error:
                        NSLocalizedString(@"EZImageGen.Failed", nil)];
                }
                return;
            }

            id balance = result[@"balance"];
            if (balance && balance != [NSNull null]) {
                [[EZEntitlementManager shared] applyKnownBalance:[balance integerValue]];
            }
            // Every variation the server returned is downloaded and saved
            // locally, not just the first: extras used to exist only
            // server-side even though the user paid for each one.
            NSMutableArray<NSString *> *signedURLs = [NSMutableArray array];
            id imagesValue = result[@"images"];
            if ([imagesValue isKindOfClass:[NSArray class]]) {
                for (id entry in (NSArray *)imagesValue) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    id urlValue = ((NSDictionary *)entry)[@"url"];
                    if ([urlValue isKindOfClass:[NSString class]] &&
                        [(NSString *)urlValue length] > 0) {
                        [signedURLs addObject:(NSString *)urlValue];
                    }
                }
            }
            if (signedURLs.count == 0) {
                // A proxy can close after the terminal event but before its
                // result body is complete. Treat this as recoverable instead
                // of making the user restart an otherwise valid edit.
                self->_lastImageEditFailureWasTransient = YES;
                [self finishImageEditWithImages:nil error:@"The image-edit service returned an incomplete result."];
                return;
            }

            self->_imageEditMissingVariationCount = 0;
            [self updateImageEditProgress:0.92 status:@"Downloading your edited image…"];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSMutableArray<UIImage *> *editedImages = [NSMutableArray array];
                NSError *firstDownloadError = nil;
                for (NSUInteger index = 0; index < signedURLs.count; index++) {
                    NSError *downloadError = nil;
                    NSURL *url = [NSURL URLWithString:signedURLs[index]];
                    NSData *editedData = url
                        ? [NSData dataWithContentsOfURL:url
                                                options:NSDataReadingMappedIfSafe
                                                  error:&downloadError]
                        : nil;
                    UIImage *editedImage = editedData.length
                        ? [UIImage imageWithData:editedData] : nil;
                    if (editedImage) {
                        [editedImages addObject:editedImage];
                    } else if (!firstDownloadError) {
                        firstDownloadError = downloadError;
                    }
                    CGFloat fraction = (CGFloat)(index + 1) / (CGFloat)signedURLs.count;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) self = weakSelf;
                        if (self && self->_isEditingImage) {
                            [self updateImageEditProgress:0.92 + 0.07 * fraction
                                                    status:nil];
                        }
                    });
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) self = weakSelf;
                    if (!self || !self->_isEditingImage) return;
                    NSUInteger missingCount = signedURLs.count - editedImages.count;
                    if (missingCount > 0) {
                        // Retrying reuses the same client_request_id, so
                        // the server returns the existing job outcome
                        // (with fresh signed URLs) instead of recharging.
                        BOOL transient =
                            [firstDownloadError.domain isEqualToString:NSURLErrorDomain] && (
                            firstDownloadError.code == NSURLErrorTimedOut ||
                            firstDownloadError.code == NSURLErrorNetworkConnectionLost ||
                            firstDownloadError.code == NSURLErrorNotConnectedToInternet ||
                            firstDownloadError.code == NSURLErrorCannotConnectToHost ||
                            firstDownloadError.code == NSURLErrorCannotFindHost ||
                            firstDownloadError.code == NSURLErrorDNSLookupFailed ||
                            firstDownloadError.code == NSURLErrorResourceUnavailable ||
                            firstDownloadError.code == NSURLErrorSecureConnectionFailed ||
                            firstDownloadError.code == NSURLErrorDataNotAllowed);
                        if (editedImages.count == 0 ||
                            (transient && self->_imageEditRetryCount < 2)) {
                            self->_lastImageEditFailureWasTransient = transient;
                            [self finishImageEditWithImages:nil error:
                                NSLocalizedString(@"EZImageGen.Failed", nil)];
                            return;
                        }
                        // Partial success with no retry left (or a
                        // non-transient failure): deliver what downloaded
                        // and let the undelivered-image sweep recover the
                        // rest instead of discarding paid variations.
                        self->_imageEditMissingVariationCount = (NSInteger)missingCount;
                        EZLogf(EZLogLevelWarning, @"IMGEDIT",
                               @"Only %lu of %lu gallery edit variations downloaded",
                               (unsigned long)editedImages.count,
                               (unsigned long)signedURLs.count);
                    }
                    [self updateImageEditProgress:1.0 status:@"Edit ready"];
                    [self finishImageEditWithImages:editedImages error:nil];
                });
            });
        }];
}

- (void)startGalleryImageEditStreamWithToken:(NSString *)token
                                        body:(NSDictionary *)body
                                  retryCount:(NSInteger)retryCount
                                       event:(EZGalleryImageStreamEventBlock)event
                                  completion:(EZGalleryImageStreamCompletionBlock)completion {
    __weak typeof(self) weakSelf = self;
    EZImageEventStream *stream = [[EZImageEventStream alloc] initWithToken:token body:body event:event
        completion:^(NSDictionary *result, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self->_imageEditStream = nil;
            NSInteger status = [error.userInfo[@"HTTPStatus"] integerValue];
            if (status == 0) status = [result[@"HTTPStatus"] integerValue];
            if (status == 401 && retryCount < 1) {
                [[EZAuthManager shared] refreshSessionIfNeeded:^(NSString *newToken, NSError *refreshError) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (refreshError || newToken.length == 0) {
                            completion(nil, refreshError ?: error);
                            return;
                        }
                        [self startGalleryImageEditStreamWithToken:newToken body:body
                                                        retryCount:retryCount + 1 event:event completion:completion];
                    });
                }];
                return;
            }
            completion(result, error);
        }];
    self->_imageEditStream = stream;
    [stream start];
}

- (void)handleImageEditStreamEvent:(NSDictionary *)event {
    NSString *type = [event[@"type"] isKindOfClass:[NSString class]] ? event[@"type"] : @"";
    CGFloat progress = [event[@"progress"] respondsToSelector:@selector(doubleValue)]
        ? [event[@"progress"] doubleValue] : _imageEditProgress;
    NSString *status = [event[@"message"] isKindOfClass:[NSString class]] ? event[@"message"] : nil;
    if (!status.length) {
        status = progress < 0.25 ? @"Preparing your image edit…" :
                 progress < 0.82 ? @"Creating your image edit…" : @"Finishing the image…";
    }

    if ([type isEqualToString:@"progress"] || [type isEqualToString:@"partial_image"]) {
        [self updateImageEditProgress:progress status:status];
    }
    if (![type isEqualToString:@"partial_image"]) return;

    NSString *base64 = [event[@"image_b64"] isKindOfClass:[NSString class]] ? event[@"image_b64"] : nil;
    if (!base64.length) return;
    _hasReceivedImageStreamPreview = YES;
    [self updateImageEditProgress:_imageEditProgress status:nil];
    static dispatch_queue_t previewDecodeQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        previewDecodeQueue = dispatch_queue_create("com.ezcompleteui.gallery-image-preview", DISPATCH_QUEUE_SERIAL);
    });
    __weak typeof(self) weakSelf = self;
    dispatch_async(previewDecodeQueue, ^{
        NSData *imageData = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
        UIImage *preview = imageData ? [UIImage imageWithData:imageData] : nil;
        if (!preview) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self->_isEditingImage || !self->_processingPreviewImageView) return;
            self->_processingPreviewImageView.image = preview;
            self->_processingPreviewImageView.hidden = NO;
        });
    });
}

- (void)updateImageEditProgress:(CGFloat)progress status:(NSString *)status {
    _imageEditProgress = MAX(_imageEditProgress, MAX(0.0, MIN(progress, 1.0)));
    // Keep the lava moving until completion, while progressively letting the
    // streamed result take visual priority.
    if (_processingLavaLayer) {
        CGFloat streamFade = _hasReceivedImageStreamPreview ? 0.58 : 1.0;
        CGFloat lavaOpacity = MAX(0.06, streamFade * (1.0 - (_imageEditProgress * 1.05)));
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _processingLavaLayer.opacity = lavaOpacity;
        [CATransaction commit];
    }
    _processingProgressLayer.strokeEnd = _imageEditProgress;
    _processingProgressLabel.text = [NSString stringWithFormat:@"%ld%%",
                                     (long)llround(_imageEditProgress * 100.0)];
    if (status.length) {
        _processingStatusLabel.text = status;
        CGSize fittingSize = [_processingStatusLabel sizeThatFits:CGSizeMake(
            MAX(0.0, CGRectGetWidth(_processingOverlay.bounds) - 40.0), 100.0)];
        CGRect labelFrame = _processingStatusLabel.frame;
        labelFrame.size.height = MIN(100.0, MAX(26.0, ceil(fittingSize.height)));
        labelFrame.origin.y = CGRectGetMaxY(_processingProgressView.frame) + 12.0;
        if (CGRectGetMaxY(labelFrame) > CGRectGetHeight(_processingOverlay.bounds) - 8.0) {
            labelFrame.origin.y = CGRectGetHeight(_processingOverlay.bounds) - CGRectGetHeight(labelFrame) - 8.0;
        }
        _processingStatusLabel.frame = labelFrame;
    }
}

- (void)advanceImageEditProgressEstimate {
    if (!_isEditingImage || _imageEditProgress >= 0.90) return;
    CGFloat remaining = 0.90 - _imageEditProgress;
    CGFloat estimate = MIN(0.90, _imageEditProgress + MAX(0.002, remaining * 0.08));
    [self updateImageEditProgress:estimate status:nil];
}

- (NSData *)PNGDataForImage:(UIImage *)image {
    if (!image) return nil;

    CGFloat maximumDimension = 2048.0;
    CGSize sourceSize = image.size;
    CGFloat largestSide = MAX(sourceSize.width, sourceSize.height);
    UIImage *prepared = image;

    if (largestSide > maximumDimension) {
        CGFloat scale = maximumDimension / largestSide;
        CGSize targetSize = CGSizeMake(floor(sourceSize.width * scale),
                                       floor(sourceSize.height * scale));
        UIGraphicsBeginImageContextWithOptions(targetSize, NO, 1.0);
        [image drawInRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
        prepared = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }

    return UIImagePNGRepresentation(prepared);
}

// A single-image edit endpoint can still receive all references as a 2×2
// contact sheet.  Each source is aspect-fit (never cropped), so the model can
// use every attachment even when it does not yet understand `images_b64`.
- (UIImage *)compositeEditSourceImage {
    return [self compositeImageForSources:[_editSourceImages copy]];
}

- (UIImage *)compositeImageForSources:(NSArray<UIImage *> *)sources {
    if (sources.count <= 1) return sources.firstObject;

    CGFloat side = 2048.0;
    CGFloat gap = 12.0;
    CGFloat tileSide = (side - gap * 3.0) / 2.0;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), YES, 1.0);
    [[UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1] setFill];
    UIRectFill(CGRectMake(0, 0, side, side));
    for (NSUInteger index = 0; index < sources.count; index++) {
        UIImage *image = sources[index];
        if (image.size.width <= 0 || image.size.height <= 0) continue;
        NSUInteger row = index / 2;
        NSUInteger column = index % 2;
        CGRect tile = CGRectMake(gap + column * (tileSide + gap),
                                 gap + row * (tileSide + gap), tileSide, tileSide);
        CGFloat scale = MIN(tile.size.width / image.size.width, tile.size.height / image.size.height);
        CGSize fittedSize = CGSizeMake(image.size.width * scale, image.size.height * scale);
        CGRect drawRect = CGRectMake(CGRectGetMidX(tile) - fittedSize.width / 2.0,
                                     CGRectGetMidY(tile) - fittedSize.height / 2.0,
                                     fittedSize.width, fittedSize.height);
        [image drawInRect:drawRect];
    }
    UIImage *composite = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return composite;
}

- (void)setImageEditing:(BOOL)editing {
    if (_isEditingImage != editing) {
        if (editing) EZKeepDeviceAwakeBegin(@"Image edit");
        else EZKeepDeviceAwakeEnd();
    }
    _isEditingImage = editing;
    _editPromptField.editable = !editing;
    _addImageButton.enabled = !editing && _editSourceImages.count < kMaxImageEditSources;
    _sendEditButton.enabled = !editing;
    _askButton.enabled = !editing;
    _surpriseButton.enabled = !editing;
    _useInGameButton.enabled = !editing;
    _shareButton.enabled = !editing;
    _downloadButton.enabled = !editing;
    _imageSettingsButton.enabled = !editing;
    _deleteButton.enabled = !editing;
    _sendEditButton.alpha = editing ? 0.92 : 1.0;

    if (editing) {
        [_sendEditButton setImage:nil forState:UIControlStateNormal];
        [_editSpinner startAnimating];
    } else {
        [_editSpinner stopAnimating];
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightBold];
        [_sendEditButton setImage:[UIImage systemImageNamed:@"arrow.up"
                                          withConfiguration:config]
                          forState:UIControlStateNormal];
    }
}

- (void)startProcessingAnimation {
    if (_processingOverlay) return;

    _imageEditProgress = 0.08;
    _hasReceivedImageStreamPreview = NO;
    _processingOverlay = [[UIView alloc] initWithFrame:_scrollView.frame];
    _processingOverlay.userInteractionEnabled = NO;
    _processingOverlay.clipsToBounds = YES;
    _processingOverlay.backgroundColor = [UIColor colorWithRed:0.03 green:0.10 blue:0.18 alpha:0.30];
    [self.view addSubview:_processingOverlay];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _processingBlurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    _processingBlurView.frame = _processingOverlay.bounds;
    _processingBlurView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _processingBlurView.alpha = 0.0;
    [_processingOverlay addSubview:_processingBlurView];

    // The old teal-and-blue lava wave returns as the lowest overlay layer.
    // Blur, streamed previews, and the circular progress meter stay above it.
    _processingLavaLayer = [CAGradientLayer layer];
    _processingLavaLayer.frame = CGRectInset(_processingOverlay.bounds,
                                             -CGRectGetWidth(_processingOverlay.bounds), 0.0);
    _processingLavaLayer.startPoint = CGPointMake(0.0, 0.5);
    _processingLavaLayer.endPoint = CGPointMake(1.0, 0.5);
    _processingLavaLayer.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithRed:0.00 green:0.95 blue:0.74 alpha:0.10].CGColor,
        (id)[UIColor colorWithRed:0.20 green:0.45 blue:1.00 alpha:0.46].CGColor,
        (id)[UIColor colorWithRed:0.00 green:0.95 blue:0.74 alpha:0.10].CGColor,
        (id)UIColor.clearColor.CGColor,
    ];
    _processingLavaLayer.locations = @[@0.0, @0.30, @0.50, @0.70, @1.0];
    _processingLavaLayer.compositingFilter = @"screenBlendMode";
    [_processingOverlay.layer insertSublayer:_processingLavaLayer atIndex:0];

    CABasicAnimation *lavaTravel = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    lavaTravel.fromValue = @(-CGRectGetWidth(_processingOverlay.bounds));
    lavaTravel.toValue = @(CGRectGetWidth(_processingOverlay.bounds));
    lavaTravel.duration = 1.65;
    lavaTravel.repeatCount = HUGE_VALF;
    lavaTravel.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_processingLavaLayer addAnimation:lavaTravel forKey:@"ez.gallery.edit.lava"];

    // Streamed previews fill the photo viewport, so each partial render is
    // immediately visible at a useful size instead of appearing as a tiny
    // thumbnail inside the old spinner.
    _processingPreviewImageView = [[UIImageView alloc] initWithFrame:_processingOverlay.bounds];
    _processingPreviewImageView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _processingPreviewImageView.contentMode = UIViewContentModeScaleAspectFit;
    _processingPreviewImageView.clipsToBounds = YES;
    _processingPreviewImageView.hidden = YES;
    [_processingOverlay addSubview:_processingPreviewImageView];

    _processingProgressView = [[UIView alloc] init];
    _processingProgressView.backgroundColor = [UIColor clearColor];
    _processingProgressView.userInteractionEnabled = NO;
    [_processingOverlay addSubview:_processingProgressView];

    _processingProgressTrackLayer = [CAShapeLayer layer];
    _processingProgressTrackLayer.fillColor = UIColor.clearColor.CGColor;
    _processingProgressTrackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
    _processingProgressTrackLayer.lineWidth = 9.0;
    _processingProgressTrackLayer.lineCap = kCALineCapRound;
    [_processingProgressView.layer addSublayer:_processingProgressTrackLayer];

    _processingProgressLayer = [CAShapeLayer layer];
    _processingProgressLayer.fillColor = UIColor.clearColor.CGColor;
    _processingProgressLayer.strokeColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0].CGColor;
    _processingProgressLayer.lineWidth = 9.0;
    _processingProgressLayer.lineCap = kCALineCapRound;
    _processingProgressLayer.strokeStart = 0.0;
    _processingProgressLayer.strokeEnd = 0.08;
    [_processingProgressView.layer addSublayer:_processingProgressLayer];

    _processingProgressLabel = [[UILabel alloc] init];
    _processingProgressLabel.adjustsFontSizeToFitWidth = YES;
    _processingProgressLabel.minimumScaleFactor = 0.5;
    _processingProgressLabel.textColor = UIColor.whiteColor;
    _processingProgressLabel.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBold];
    _processingProgressLabel.textAlignment = NSTextAlignmentCenter;
    _processingProgressLabel.backgroundColor = [UIColor colorWithWhite:0.02 alpha:0.72];
    _processingProgressLabel.layer.cornerRadius = 23.0;
    _processingProgressLabel.clipsToBounds = YES;
    [_processingProgressView addSubview:_processingProgressLabel];

    _processingStatusLabel = [[UILabel alloc] init];
    _processingStatusLabel.adjustsFontSizeToFitWidth = YES;
    _processingStatusLabel.minimumScaleFactor = 0.5;
    _processingStatusLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _processingStatusLabel.textColor = [UIColor whiteColor];
    _processingStatusLabel.textAlignment = NSTextAlignmentCenter;
    _processingStatusLabel.numberOfLines = 0;
    _processingStatusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _processingStatusLabel.shadowColor = [UIColor colorWithWhite:0 alpha:0.8];
    _processingStatusLabel.shadowOffset = CGSizeMake(0, 1);
    [_processingOverlay addSubview:_processingStatusLabel];
    [self layoutProcessingOverlay];
    [self updateImageEditProgress:_imageEditProgress status:@"Preparing your image edit…"];
    _imageEditProgressTimer = [NSTimer scheduledTimerWithTimeInterval:4.0
                                                                target:self
                                                              selector:@selector(advanceImageEditProgressEstimate)
                                                              userInfo:nil
                                                               repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_imageEditProgressTimer forMode:NSRunLoopCommonModes];

    [UIView animateWithDuration:0.45 animations:^{
        self->_processingBlurView.alpha = 0.90;
        self->_processingOverlay.alpha = 1.0;
    } completion:nil];
}

- (void)layoutProcessingOverlay {
    if (!_processingOverlay) return;
    _processingOverlay.frame = _scrollView.frame;
    _processingBlurView.frame = _processingOverlay.bounds;
    _processingLavaLayer.frame = CGRectInset(_processingOverlay.bounds,
                                             -CGRectGetWidth(_processingOverlay.bounds), 0.0);
    _processingPreviewImageView.frame = _processingOverlay.bounds;

    CGFloat minDimension = MIN(CGRectGetWidth(_processingOverlay.bounds),
                               CGRectGetHeight(_processingOverlay.bounds));
    CGFloat diameter = MIN(220.0, MAX(136.0, minDimension * 0.68));
    diameter = MIN(diameter, minDimension - 16.0);
    diameter = MAX(96.0, diameter);
    _processingProgressView.frame = CGRectMake(
        CGRectGetMidX(_processingOverlay.bounds) - diameter / 2.0,
        CGRectGetMidY(_processingOverlay.bounds) - diameter / 2.0,
        diameter, diameter);

    CGRect ringBounds = _processingProgressView.bounds;
    CGFloat radius = MIN(CGRectGetWidth(ringBounds), CGRectGetHeight(ringBounds)) / 2.0 - 7.0;
    CGPathRef ringPath = [UIBezierPath bezierPathWithArcCenter:
        CGPointMake(CGRectGetMidX(ringBounds), CGRectGetMidY(ringBounds))
        radius:radius startAngle:-(CGFloat)M_PI_2 endAngle:(CGFloat)(M_PI * 1.5) clockwise:YES].CGPath;
    _processingProgressTrackLayer.frame = ringBounds;
    _processingProgressTrackLayer.path = ringPath;
    _processingProgressLayer.frame = ringBounds;
    _processingProgressLayer.path = ringPath;
    _processingProgressLabel.frame = CGRectMake(CGRectGetMidX(ringBounds) - 48.0,
                                                 CGRectGetMidY(ringBounds) - 31.0,
                                                 96.0, 62.0);

    CGFloat labelWidth = MAX(0.0, CGRectGetWidth(_processingOverlay.bounds) - 40.0);
    _processingStatusLabel.frame = CGRectMake(20.0,
        CGRectGetMaxY(_processingProgressView.frame) + 12.0, labelWidth, 32.0);
    [self updateImageEditProgress:_imageEditProgress status:_processingStatusLabel.text];
}

- (BOOL)shouldRetryLastImageEditFailure {
    return _lastImageEditFailureWasTransient && _imageEditRetryCount < 2;
}

- (void)stopProcessingAnimationWithCompletion:(void (^)(void))completion {
    [_imageEditProgressTimer invalidate];
    _imageEditProgressTimer = nil;
    [_processingOverlay.layer removeAllAnimations];
    [_processingLavaLayer removeAllAnimations];

    [UIView animateWithDuration:0.34 animations:^{
        self->_processingOverlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self->_processingOverlay removeFromSuperview];
        self->_processingOverlay = nil;
        self->_processingBlurView = nil;
        self->_processingLavaLayer = nil;
        self->_processingPreviewImageView = nil;
        self->_processingProgressView = nil;
        self->_processingProgressTrackLayer = nil;
        self->_processingProgressLayer = nil;
        self->_processingProgressLabel = nil;
        self->_processingStatusLabel = nil;
        if (completion) completion();
    }];
}

- (void)finishImageEditWithImages:(NSArray<UIImage *> *)editedImages error:(NSString *)errorMessage {
    // Interrupted before delivery with a server-confirmed refund: no
    // IOU, no error card — silently retry with a fresh
    // client_request_id. A bare resume_deadline is synthesized
    // client-side and the job may still finish and settle, so it is
    // NOT retried fresh (that would pay twice); it falls through to
    // StillCreating + the undelivered sweep, keeping its id.
    if (errorMessage.length > 0 && _lastImageEditResumeDeadline &&
        _lastImageEditFailureRefunded && _imageEditRetryCount < 2) {
        _imageEditRetryCount++;
        _lastImageEditResumeDeadline = NO;
        _imageEditClientRequestID = [NSUUID UUID].UUIDString;
        [self updateImageEditProgress:_imageEditProgress status:[NSString stringWithFormat:
            NSLocalizedString(@"EZImageGen.RetryingFormat", nil), (long)_imageEditRetryCount]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self.viewIfLoaded.window || !self->_isEditingImage) return;
            self->_isRetryingImageEdit = YES;
            [self sendImageEditTapped];
        });
        return;
    }
    if (errorMessage.length > 0 && [self shouldRetryLastImageEditFailure]) {
        _imageEditRetryCount++;
        [self updateImageEditProgress:_imageEditProgress status:[NSString stringWithFormat:
            NSLocalizedString(@"EZImageGen.RetryingFormat", nil), (long)_imageEditRetryCount]];
        EZLogf(EZLogLevelWarning, @"IMGEDIT", @"Transient gallery edit failure; retry %ld: %@",
               (long)_imageEditRetryCount, errorMessage);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self.viewIfLoaded.window || !self->_isEditingImage) return;
            self->_isRetryingImageEdit = YES;
            [self sendImageEditTapped];
        });
        return;
    }

    // Terminal outcome (success or failure): the next user tap mints a
    // fresh client_request_id. Automatic retries returned above and keep
    // reusing this session's id. A resume deadline is not terminal
    // server-side, so its id is kept for the re-tap (see above).
    if (!_lastImageEditResumeDeadline) _imageEditClientRequestID = nil;
    // Success stays locked until the background PNG encode/save
    // lands (its completion unlocks): unlocking here let delete /
    // share / a new edit race the save, whose completion then
    // unconditionally replaced image/filePath/sources.

    if (errorMessage.length > 0 || editedImages.count == 0) {
        // Friendly localized copy only in the error label, whatever the
        // internal failure text was.
        NSString *displayMessage = _lastImageEditResumeDeadline
            ? NSLocalizedString(@"EZImageGen.StillCreatingCheckGallery", nil)
            : _lastImageEditFailureRefunded
            ? NSLocalizedString(@"EZImageGen.FailedRefunded", nil)
            : NSLocalizedString(@"EZImageGen.Failed", nil);
        if (_imageEditUsageLogPending) {
            [[EZEntitlementManager shared] completeUsageLogWithImagesReturned:0
                                                                     errorText:displayMessage];
            _imageEditUsageLogPending = NO;
        }
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:nil];
        // Same undelivered-image sweep the chat path runs, via the chat
        // controller that owns it. On a resume deadline the job may still
        // land, so sweep again shortly after.
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"EZRecoverUndeliveredGalleryImages" object:nil];
        if (_lastImageEditResumeDeadline) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"EZRecoverUndeliveredGalleryImages" object:nil];
            });
        }
        [self setImageEditing:NO];
        [self stopProcessingAnimationWithCompletion:nil];
        [self showImageEditError:displayMessage];
        return;
    }

    if (_imageEditUsageLogPending) {
        [[EZEntitlementManager shared] completeUsageLogWithImagesReturned:(NSInteger)editedImages.count errorText:nil];
        _imageEditUsageLogPending = NO;
    }

    [self stopProcessingAnimationWithCompletion:^{
        // An edit is always a new attachment. EZAttachmentSave UUID-prefixes
        // the filename, so this write cannot replace the source asset.
        NSString *sourcePath = self->_editSourceFilePath ?: self.filePath;
        // PNG-encode and write every variation off the main thread;
        // encoding up to four full-size results here froze the UI.
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSString *> *savedPaths = [NSMutableArray array];
        NSMutableArray<UIImage *> *savedImages = [NSMutableArray array];
        NSInteger saveFailureCount = 0;
        for (UIImage *variationImage in editedImages) {
            NSData *savedData = [weakSelf PNGDataForImage:variationImage];
            NSString *savedPath = savedData.length
                ? EZPhotoGallerySaveWithOrigin(savedData, @"gallery_edit.png", @"edited") : nil;
            if (!savedPath.length) {
                saveFailureCount++;
                continue;
            }
            if ([savedPath isEqualToString:sourcePath] ||
                [savedPaths containsObject:savedPath]) {
                continue;
            }
            [savedPaths addObject:savedPath];
            [savedImages addObject:variationImage];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        [self setImageEditing:NO];
        // The prepared payloads are tens of MB of base64; the edit is
        // done, don't retain them for the controller's lifetime.
        self->_preparedPayloadSources = nil;
        self->_preparedImagePayloads = nil;
        self->_preparedCompatibilityPayload = nil;
        if (savedPaths.count == 0) {
            NSInteger missing = self->_imageEditMissingVariationCount +
                saveFailureCount;
            self->_imageEditMissingVariationCount = 0;
            if (missing > 0) {
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"EZRecoverUndeliveredGalleryImages" object:nil];
            }
            // saveFailureCount == 0 means every variation deduped to
            // a file already on disk — that is success, not an error.
            if (saveFailureCount > 0) {
                [self showImageEditError:@"The edit completed, but could not be saved as a new gallery image."];
            }
            return;
        }
        NSInteger missingCount = self->_imageEditMissingVariationCount +
            saveFailureCount;
        self->_imageEditMissingVariationCount = 0;
        UIImage *editedImage = savedImages.firstObject;
        NSString *newFilePath = savedPaths.firstObject;

        // Keep the original in the detail controller's gallery sequence and
        // add each generated variation as its own newest item. The displayed image
        // changes only as a preview of that new item; no source file is moved,
        // overwritten, or deleted.
        NSMutableArray<NSString *> *updatedPaths = [self.galleryFilePaths mutableCopy] ?: [NSMutableArray array];
        [updatedPaths removeObjectsInArray:savedPaths];
        [updatedPaths insertObjects:savedPaths
                          atIndexes:[NSIndexSet indexSetWithIndexesInRange:
                                     NSMakeRange(0, savedPaths.count)]];
        self.galleryFilePaths = updatedPaths;
        self->_galleryIndex = 0;
        self.image = editedImage;
        self->_hasEditedImage = YES;
        self.filePath = newFilePath;
        [self updateImageSummary];
        [_editSourcePaths removeAllObjects];
        [_editSourcePaths addObject:newFilePath];
        [_editSourceImages removeAllObjects];
        [_editSourceImages addObject:editedImage];
        // Every saved variation on screen at once in the 2-4 grid.
        // A single result keeps the plain preview.  The selected photo
        // (share/delete/next edit) is the first variation until a tile
        // is tapped or the user swipes to another item.
        if (savedImages.count > 1) {
            self->_variationResultImages = [savedImages copy];
            self->_variationResultPaths = [savedPaths copy];
        } else {
            [self clearVariationResults];
        }
        [self rebuildImageGridViewsForImages:
            self->_variationResultImages.count > 1
                ? self->_variationResultImages : savedImages];
        [self->_scrollView setZoomScale:1.0 animated:NO];
        [UIView transitionWithView:self->_imageCanvas
                          duration:0.42
                           options:UIViewAnimationOptionTransitionCrossDissolve |
                                   UIViewAnimationOptionCurveEaseInOut
                        animations:^{
            [self.view setNeedsLayout];
            [self.view layoutIfNeeded];
        } completion:nil];

        NSMutableDictionary *prompts = [[[NSUserDefaults standardUserDefaults]
            dictionaryForKey:kGalleryImagePromptsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSString *savedPath in savedPaths) {
            prompts[savedPath] = self->_editPromptField.text ?: @"";
        }
        [[NSUserDefaults standardUserDefaults] setObject:prompts forKey:kGalleryImagePromptsKey];
        self.imagePrompt = self->_editPromptField.text;

        // Gallery edits bypass the chat controller, so save their one memory
        // entry here after the edited asset has been written successfully.
        NSString *prompt = [self->_editPromptField.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *token = [EZAuthManager shared].accessToken;
        if (prompt.length > 0 && token.length > 0) {
            NSString *answer = [NSString stringWithFormat:NSLocalizedString(@"EZGallery.EditedAGalleryImagePer", nil), prompt];
            NSArray<NSString *> *attachments = [savedPaths copy];
            createMemoryFromCompletion(prompt, answer, token, nil, attachments,
            ^(NSString *entry) {
                if (entry) EZLog(EZLogLevelInfo, @"MEMORY", @"Saved gallery image-edit memory");
            });
        }

        if (missingCount > 0) {
            // Some paid variations are only on the server; ask the same
            // undelivered-image sweep the failure path uses to recover
            // them into the gallery.  No placeholder tile or IOU label:
            // the grid shows exactly what arrived, and the sweep lands
            // the rest in the gallery silently.
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"EZRecoverUndeliveredGalleryImages" object:nil];
        }
        });
        });
    }];
}

// High-tier quality denied for a non-subscriber: localized line in the
// editor plus the styled paywall routing to the store.
- (void)presentGalleryImageQualityPaywall {
    [self showImageEditError:
        NSLocalizedString(@"EZSubscription.ImageSettingsRequired", nil)];
    [[EZEntitlementManager shared]
        presentPurchaseGatePaywallFromPresenter:self
                                          title:NSLocalizedString(@"EZSubscription.RequiredTitle", nil)
                                        message:NSLocalizedString(@"EZSubscription.ImageSettingsRequired", nil)
                                   primaryTitle:NSLocalizedString(@"EZSubscription.ViewPlans", nil)
                                    featureName:NSLocalizedString(@"EZImageSettings.ImageSettings", nil)];
}

- (BOOL)isGalleryImageEditInsufficientCoinsValue:(id)value {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *normalized = [(NSString *)value lowercaseString];
    return [normalized isEqualToString:@"insufficient_coins"] ||
           [normalized isEqualToString:@"not_enough_coins"] ||
           ([normalized containsString:@"insufficient"] &&
            [normalized containsString:@"coin"]) ||
           ([normalized containsString:@"not enough"] &&
            [normalized containsString:@"coin"]);
}

// Insufficient balance is a dead end if it only paints the small error
// label: open the coin store over the editor, with its low-coins banner,
// so the user can top up and return to the same prompt and photo.
- (void)presentGalleryImageEditCoinStore {
    [self showImageEditError:NSLocalizedString(@"EZDubbing.NotEnoughCoins", nil)];
    if (!self.view.window) return;

    UIViewController *presenter = self;
    while (presenter.presentedViewController &&
           !presenter.presentedViewController.isBeingDismissed) {
        presenter = presenter.presentedViewController;
        UIViewController *presentedRoot = presenter;
        if ([presenter isKindOfClass:UINavigationController.class]) {
            presentedRoot = ((UINavigationController *)presenter).viewControllers.firstObject;
        }
        if ([presentedRoot isKindOfClass:EZCoinStoreViewController.class]) return;
    }
    if (presenter.presentedViewController) {
        // A sheet is mid-dismissal; presenting now would be dropped.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf presentGalleryImageEditCoinStore];
        });
        return;
    }

    EZCoinStoreViewController *store = [[EZCoinStoreViewController alloc] init];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName =
        NSLocalizedString(@"EZCoinStore.Feature.ImageEditing", nil);
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:store];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (void)showImageEditError:(NSString *)message {
    _editErrorLabel.text = message.length ? message : NSLocalizedString(@"EZGallery.ImageEditCouldNotBeCompleted", nil);
    _editErrorLabel.hidden = NO;
    EZLogf(EZLogLevelWarning, @"IMGEDIT", @"Gallery edit failed: %@", _editErrorLabel.text);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        [_imageEditTask cancel];
        _imageEditTask = nil;
        [_imageEditStream cancel];
        _imageEditStream = nil;
        [_imageEditProgressTimer invalidate];
        _imageEditProgressTimer = nil;
        [self setImageEditing:NO];
    }
}

- (void)dealloc {
    // Covers teardown paths where UIKit does not call viewWillDisappear.
    if (_isEditingImage) EZKeepDeviceAwakeEnd();
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// The toolbar action buttons share the drawer's card treatment: a
// deep tint of the button's own hue as a vertical gradient, a hairline
// border, and the bright hue reserved for the icon and label — instead
// of the old flat candy fills.
static UIColor *EZDetailLighten(UIColor *color, CGFloat amount) {
    CGFloat h, s, b, a;
    if (![color getHue:&h saturation:&s brightness:&b alpha:&a])
        return color;
    return [UIColor colorWithHue:h saturation:MAX(0.0, s - amount * 0.35)
                       brightness:MIN(1.0, b + amount) alpha:a];
}

static UIColor *EZDetailDarken(UIColor *color, CGFloat amount) {
    CGFloat h, s, b, a;
    if (![color getHue:&h saturation:&s brightness:&b alpha:&a])
        return color;
    return [UIColor colorWithHue:h saturation:MIN(1.0, s + amount * 0.2)
                       brightness:MAX(0.0, b * (1.0 - amount)) alpha:a];
}

- (UIButton *)makeButtonTitle:(NSString *)title icon:(NSString *)iconName
                   accentColor:(UIColor *)color dark:(BOOL)dark {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.layer.cornerRadius  = 16;
    btn.layer.masksToBounds = YES;
    btn.layer.borderWidth   = 1.0;
    btn.layer.borderColor   = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;

    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.name = @"ezBtnGradient";
    gradient.colors = @[(id)EZDetailLighten(color, 0.30).CGColor,
                        (id)EZDetailDarken(color, 0.45).CGColor];
    gradient.startPoint = CGPointMake(0.5, 0.0);
    gradient.endPoint   = CGPointMake(0.5, 1.0);
    [btn.layer insertSublayer:gradient atIndex:0];

    // Content color: the gold card keeps its bright gold on bronze (that
    // pairing reads fine); every other card gets white. Deriving the
    // label color from the card's own accent put blue text on the blue
    // gradient and pink on the purple — unreadable by construction.
    UIColor *contentColor = dark ? [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0]
                                 : [UIColor whiteColor];
    btn.tintColor = contentColor;

    UIImageSymbolConfiguration *symbolConfig = [UIImageSymbolConfiguration configurationWithPointSize:15
                                                                                              weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [UIImage systemImageNamed:iconName withConfiguration:symbolConfig];

    // Content: icon above a centered, wrapping title — the layout the
    // configuration version was built for. It is laid out with plain
    // subviews instead of UIButtonConfiguration: on the current build
    // the configuration's content stopped rendering entirely (the three
    // cards showed as empty gradients), and this project's build setup
    // has bitten the configuration API before (the missing
    // plainConfiguration factory, ed5a432). A label and an image view
    // cannot be blanked that way. The stack ignores touches, so the
    // button still receives every tap.
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.tintColor = contentColor;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.userInteractionEnabled = NO;

    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = contentColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.85;
    label.userInteractionEnabled = NO;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, label]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 3;
    stack.userInteractionEnabled = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:btn.leadingAnchor constant:6],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:btn.trailingAnchor constant:-6],
        [stack.topAnchor constraintGreaterThanOrEqualToAnchor:btn.topAnchor constant:4],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:btn.bottomAnchor constant:-4],
    ]];
    return btn;
}

- (void)ez_alignGradientOfButton:(UIButton *)btn {
    for (CALayer *layer in btn.layer.sublayers) {
        if ([layer.name isEqualToString:@"ezBtnGradient"]) {
            layer.frame = btn.bounds;
            return;
        }
    }
}

- (UIButton *)makeIconButton:(NSString *)iconName color:(UIColor *)color {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.backgroundColor    = [UIColor colorWithWhite:1 alpha:0.07];
    btn.layer.cornerRadius = 14;
    btn.tintColor          = color;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18
                                                                                       weight:UIImageSymbolWeightMedium];
    [btn setImage:[UIImage systemImageNamed:iconName withConfiguration:cfg] forState:UIControlStateNormal];
    return btn;
}

- (void)handleGallerySwipe:(UISwipeGestureRecognizer *)gesture {
    if (_isEditingImage || self.galleryFilePaths.count < 2) return;
    NSInteger destination = (NSInteger)_galleryIndex +
        (gesture.direction == UISwipeGestureRecognizerDirectionLeft ? 1 : -1);
    if (destination < 0 || destination >= (NSInteger)self.galleryFilePaths.count) return;
    [self showPhotoAtGalleryIndex:(NSUInteger)destination animated:YES];
}

- (void)showPhotoAtGalleryIndex:(NSUInteger)index animated:(BOOL)animated {
    if (index >= self.galleryFilePaths.count || _isEditingImage) return;
    NSString *path = self.galleryFilePaths[index];
    UIImage *image = EZImageFromFilePath(path);
    if (!image) return;

    void (^applyPhoto)(void) = ^{
        self->_galleryIndex = index;
        self.image = image;
        self.filePath = path;
        self->_editSourceFilePath = [path copy];
        self.imagePrompt = EZGalleryPromptForPath(path);
        [self updateImageSummary];
        self->_originalImageForShare = image;
        self->_hasEditedImage = NO;
        [self clearVariationResults];
        [self->_editSourceImages removeAllObjects];
        [self->_editSourceImages addObject:image];
        [self->_editSourcePaths removeAllObjects];
        [self->_editSourcePaths addObject:path];
        [self rebuildImageGridViewsForImages:@[image]];
        self->_imageCanvas.transform = CGAffineTransformIdentity;
        [self->_scrollView setZoomScale:1.0 animated:NO];
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    };
    if (animated) {
        [UIView transitionWithView:_imageCanvas duration:0.22
                           options:UIViewAnimationOptionTransitionCrossDissolve |
                                   UIViewAnimationOptionCurveEaseInOut
                        animations:applyPhoto completion:nil];
    } else {
        applyPhoto();
    }
}

// ── Actions ───────────────────────────────────────────────────────────────────

- (void)askTapped {
    // Keep the gallery asset's original path and bytes. Posting only the
    // decoded UIImage forced the chat handoff to JPEG-encode it into a temp
    // file, which then looked like a new asset and was saved back here as a
    // duplicate. Edits still create new files through their explicit flow.
    if (self.filePath.length && [[NSFileManager defaultManager] fileExistsAtPath:self.filePath]) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:EZAttachImageToChat
                          object:nil
                        userInfo:@{ @"filePath": self.filePath }];
        [self dismissAllTheWay];
        return;
    }
    [[NSNotificationCenter defaultCenter]
        postNotificationName:EZAttachImageToChat
                      object:nil
                    userInfo:@{ @"image": self.image }];
    [self dismissAllTheWay];
}

- (void)useInVideoGameTapped {
    UIViewController *presenter = self.navigationController.presentingViewController;
    if (!presenter) return;

    UIImage *selectedImage = self.image;
    [presenter dismissViewControllerAnimated:YES completion:^{
        BRCustomGameCreatorViewController *workshop = [[BRCustomGameCreatorViewController alloc] init];
        workshop.initialWorkshopImage = selectedImage;
        UINavigationController *gameNavigation =
            [[UINavigationController alloc] initWithRootViewController:workshop];
        gameNavigation.modalPresentationStyle = UIModalPresentationPageSheet;
        [presenter presentViewController:gameNavigation animated:YES completion:nil];
    }];
}

- (void)shareTapped {
    __weak typeof(self) weakSelf = self;
    BOOL isGIF = !_hasEditedImage && EZFileIsAnimatedGIF(self.filePath);
    EZPresentPhotoExportPicker(self, _hasEditedImage && _originalImageForShare,
        ^{ [weakSelf shareGIFWithStyle:EZShareGIFStyleOriginalReveal]; },
        ^{ [weakSelf shareGIFWithStyle:EZShareGIFStyleMotionTransition]; },
        ^{ [weakSelf shareBrandedImageWithOriginalCard:YES]; },
        ^{ [weakSelf shareBrandedImageWithOriginalCard:NO]; },
        ^{ [weakSelf downloadTapped]; },
        isGIF ? ^{ [weakSelf convertGIFToVideoTapped]; } : nil,
        isGIF ? ^{ [weakSelf addSoundToGIFTapped]; } : nil);
}

- (UIMenu *)shareMenu {
    __weak typeof(self) weakSelf = self;
    UIAction *brandedShare = [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.ShareBrandedImage", nil)
                                                  image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                             identifier:nil
                                                handler:^(__kindof UIAction *action) {
        [weakSelf shareBrandedImageWithOriginalCard:NO];
    }];
    UIAction *download = [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.DownloadImage", nil)
                                              image:[UIImage systemImageNamed:@"arrow.down.to.line"]
                                         identifier:nil
                                            handler:^(__kindof UIAction *action) {
        [weakSelf downloadTapped];
    }];
    if (!_hasEditedImage && EZFileIsAnimatedGIF(self.filePath)) {
        UIAction *convert = [UIAction actionWithTitle:NSLocalizedString(@"EZMedia.ConvertGIFToVideo", nil)
                                                image:[UIImage systemImageNamed:@"film"]
                                           identifier:nil
                                              handler:^(__kindof UIAction *action) {
            [weakSelf convertGIFToVideoTapped];
        }];
        UIAction *addSound = [UIAction actionWithTitle:NSLocalizedString(@"EZMedia.AddSound", nil)
                                                 image:[UIImage systemImageNamed:@"waveform"]
                                            identifier:nil
                                               handler:^(__kindof UIAction *action) {
            [weakSelf addSoundToGIFTapped];
        }];
        return [UIMenu menuWithTitle:NSLocalizedString(@"EZGallery.Export", nil)
                            children:@[brandedShare, download, convert, addSound]];
    }
    if (!_hasEditedImage || !_originalImageForShare) {
        return [UIMenu menuWithTitle:NSLocalizedString(@"EZGallery.Export", nil) children:@[brandedShare, download]];
    }
    UIAction *brandedShareWithOriginal =
        [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.ShareBrandedOriginal", nil)
                             image:[UIImage systemImageNamed:@"rectangle.inset.filled"]
                        identifier:nil
                           handler:^(__kindof UIAction *action) {
            [weakSelf shareBrandedImageWithOriginalCard:YES];
        }];
    UIAction *revealGIF = [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.GifOriginalReveal", nil)
                                               image:[UIImage systemImageNamed:@"rectangle.inset.filled.and.person.filled"]
                                          identifier:nil
                                             handler:^(__kindof UIAction *action) {
        [weakSelf shareGIFWithStyle:EZShareGIFStyleOriginalReveal];
    }];
    UIAction *motionGIF = [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.GifMotionTransition", nil)
                                               image:[UIImage systemImageNamed:@"sparkles.rectangle.stack"]
                                          identifier:nil
                                             handler:^(__kindof UIAction *action) {
        [weakSelf shareGIFWithStyle:EZShareGIFStyleMotionTransition];
    }];
    return [UIMenu menuWithTitle:NSLocalizedString(@"EZGallery.Export", nil) children:@[
        revealGIF, motionGIF, brandedShareWithOriginal, brandedShare, download
    ]];
}

- (void)shareBrandedImage {
    [self shareBrandedImageWithOriginalCard:_hasEditedImage];
}

- (void)shareBrandedImageWithOriginalCard:(BOOL)showOriginalCard {
    if (!_hasEditedImage && EZFileIsAnimatedGIF(self.filePath)) {
        // Branding re-renders the image as a still, which would flatten
        // the animation. Share the original file so the GIF stays a GIF.
        id gifItem = EZShareItemForFilePath(self.filePath);
        if (!gifItem) return;
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[gifItem]
          applicationActivities:nil];
        share.popoverPresentationController.sourceView = _shareButton;
        [self presentViewController:share animated:YES completion:nil];
        return;
    }
    UIImage *brandedImage = [self shareImageWithBrandingForImage:self.image
                                                  showOriginalCard:showOriginalCard];
    id exportItem = brandedImage ?: self.image;
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[exportItem] applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)shareGIFWithStyle:(EZShareGIFStyle)style {
    NSURL *gifURL = [self animatedShareGIFURLWithStyle:style];
    if (!gifURL) {
        // Never quietly substitute a JPEG for a requested GIF.  A static
        // fallback makes this look like the export worked while losing the
        // animation.  Leave the detail view in place and expose a small,
        // visible retry state instead.
        EZLog(EZLogLevelError, @"GALLERY", @"GIF export could not create its .gif file.");
        [_shareButton setImage:[UIImage systemImageNamed:@"exclamationmark.triangle"]
                      forState:UIControlStateNormal];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self->_shareButton setImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                  forState:UIControlStateNormal];
        });
        return;
    }
    // Vend the GIF bytes under the GIF type so no extension infers a
    // still from the first frame.
    id gifItem = EZShareItemForFilePath(gifURL.path) ?: (id)gifURL;
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[gifItem] applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    [self presentViewController:share animated:YES completion:nil];
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                         configurationForMenuAtLocation:(CGPoint)location {
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                    previewProvider:nil
                                                     actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        UIAction *save = [UIAction actionWithTitle:NSLocalizedString(@"EZGallery.SaveToPhotos", nil)
                                              image:[UIImage systemImageNamed:@"arrow.down.to.line"]
                                         identifier:nil
                                            handler:^(__kindof UIAction *action) {
            [self downloadTapped];
        }];
        UIAction *copy = [UIAction actionWithTitle:NSLocalizedString(@"EZBubbleCell.Copy", nil)
                                             image:[UIImage systemImageNamed:@"doc.on.doc"]
                                        identifier:nil
                                           handler:^(__kindof UIAction *action) {
            // GIFs copy as GIF data, not a flattened still.
            EZCopyImageFileToPasteboard(self.filePath);
        }];
        UIMenu *menu = [self shareMenu];
        return [UIMenu menuWithTitle:menu.title
                            children:[menu.children arrayByAddingObjectsFromArray:@[save, copy]]];
    }];
}

// Builds a lightweight, looping GIF for edited images. Both choices retain the
// prompt/branding; the reveal version ends with the original as a lower-right
// card, while the motion version creates a gentle camera-like transition.
- (NSURL *)animatedShareGIFURLWithStyle:(EZShareGIFStyle)style {
    if (!_hasEditedImage || !_originalImageForShare || !self.image) return nil;
    UIImage *before = [self shareImageWithBrandingForImage:_originalImageForShare showOriginalCard:NO];
    UIImage *after = [self shareImageWithBranding];
    if (!before.CGImage || !after.CGImage) return nil;

    CGFloat maxSide = 900.0;
    CGFloat scale = MIN(1.0, maxSide / MAX(after.size.width, after.size.height));
    CGSize frameSize = CGSizeMake(floor(after.size.width * scale), floor(after.size.height * scale));
    if (frameSize.width < 1 || frameSize.height < 1) return nil;

    NSMutableData *data = [NSMutableData data];
    // One opening frame + ten transition frames + one final frame + ten
    // reverse-transition frames.  This count must match the images added
    // below; declaring 14 (the old animation's count) makes ImageIO reject
    // finalization and leaves no file to share.
    const size_t frameCount = 22;
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, CFSTR("com.compuserve.gif"), frameCount, NULL);
    if (!destination) return nil;
    NSDictionary *gifProperties = @{(NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFLoopCount: @0}};
    CGImageDestinationSetProperties(destination, (__bridge CFDictionaryRef)gifProperties);

    void (^addFrame)(UIImage *, CGFloat) = ^(UIImage *image, CGFloat delay) {
        UIGraphicsBeginImageContextWithOptions(frameSize, YES, 1.0);
        [[UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1] setFill];
        UIRectFill((CGRect){CGPointZero, frameSize});
        CGFloat imageScale = MIN(frameSize.width / image.size.width, frameSize.height / image.size.height);
        CGSize size = CGSizeMake(image.size.width * imageScale, image.size.height * imageScale);
        [image drawInRect:CGRectMake((frameSize.width - size.width) / 2.0,
                                     (frameSize.height - size.height) / 2.0,
                                     size.width, size.height)];
        UIImage *frame = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        NSDictionary *frameProperties = @{
            (NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFDelayTime: @(delay)}
        };
        CGImageDestinationAddImage(destination, frame.CGImage, (__bridge CFDictionaryRef)frameProperties);
    };

    addFrame(before, 0.85);
    for (NSInteger step = 1; step <= 10; step++) {
        CGFloat progress = step / 10.0;
        UIImage *frame = style == EZShareGIFStyleOriginalReveal
            ? [self originalRevealFrameForProgress:progress]
            : [self motionTransitionFrameFrom:before to:after progress:progress];
        addFrame(frame, 0.09);
    }
    addFrame(after, 1.15);
    for (NSInteger step = 9; step >= 0; step--) {
        CGFloat progress = step / 10.0;
        UIImage *frame = style == EZShareGIFStyleOriginalReveal
            ? [self originalRevealFrameForProgress:progress]
            : [self motionTransitionFrameFrom:before to:after progress:progress];
        addFrame(frame, 0.09);
    }

    if (!CGImageDestinationFinalize(destination)) {
        CFRelease(destination);
        return nil;
    }
    CFRelease(destination);
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"EZCompleteAI-edit-%@.gif", NSUUID.UUID.UUIDString]];
    return [data writeToFile:path atomically:YES] ? [NSURL fileURLWithPath:path] : nil;
}

- (UIImage *)originalRevealFrameForProgress:(CGFloat)progress {
    UIImage *finalImage = [self shareImageWithBranding];
    if (!finalImage || !_originalImageForShare) return finalImage;
    CGFloat width = self.image.size.width;
    CGFloat border = MAX(12.0, width * 0.022);
    CGFloat headerHeight = MAX(58.0, width * 0.095);
    CGRect imageArea = CGRectMake(border, border + headerHeight,
                                  width - border * 2.0, self.image.size.height);
    CGRect cardRect = [self originalCardRectInImageArea:imageArea border:border];
    CGRect target = CGRectInset(cardRect, 4.0, 4.0);
    CGRect overlay = CGRectMake(imageArea.origin.x + (target.origin.x - imageArea.origin.x) * progress,
                                imageArea.origin.y + (target.origin.y - imageArea.origin.y) * progress,
                                imageArea.size.width + (target.size.width - imageArea.size.width) * progress,
                                imageArea.size.height + (target.size.height - imageArea.size.height) * progress);
    UIGraphicsBeginImageContextWithOptions(finalImage.size, YES, finalImage.scale);
    [finalImage drawAtPoint:CGPointZero];
    UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:overlay cornerRadius:12.0 * progress];
    [clip addClip];
    [_originalImageForShare drawInRect:EZAspectFitRect(_originalImageForShare.size, overlay)];
    UIImage *frame = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return frame;
}

- (UIImage *)motionTransitionFrameFrom:(UIImage *)before to:(UIImage *)after progress:(CGFloat)progress {
    CGSize size = after.size;
    UIGraphicsBeginImageContextWithOptions(size, YES, after.scale);
    CGRect bounds = (CGRect){CGPointZero, size};
    CGFloat beforeScale = 1.0 + progress * 0.055;
    CGRect beforeRect = CGRectInset(bounds, -size.width * (beforeScale - 1.0) / 2.0,
                                    -size.height * (beforeScale - 1.0) / 2.0);
    beforeRect.origin.x -= size.width * 0.035 * progress;
    [before drawInRect:EZAspectFillRect(before.size, beforeRect)];
    CGFloat afterScale = 1.055 - progress * 0.055;
    CGRect afterRect = CGRectInset(bounds, -size.width * (afterScale - 1.0) / 2.0,
                                   -size.height * (afterScale - 1.0) / 2.0);
    afterRect.origin.x += size.width * 0.035 * (1.0 - progress);
    [after drawInRect:EZAspectFillRect(after.size, afterRect)
            blendMode:kCGBlendModeNormal alpha:progress];
    UIImage *frame = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return frame;
}

- (BOOL)beginMediaWorkWithTitle:(NSString *)title {
    if (_mediaWorkInFlight) return NO;
    _mediaWorkInFlight = YES;
    _mediaProgressOverlay = EZShowGalleryMediaProgress(self, title);
    return YES;
}

- (void)endMediaWork {
    _mediaWorkInFlight = NO;
    [_mediaProgressOverlay removeFromSuperview];
    _mediaProgressOverlay = nil;
}

- (void)saveConvertedVideo:(NSURL *)videoURL {
    __weak typeof(self) weakSelf = self;
    [EZFileConvertTools saveVideoToGalleryAndPhotosAtURL:videoURL
                                              completion:^(NSString *galleryPath, NSError *error) {
        // The temp export goes away, but never the gallery file itself
        // when the save found the source already in the gallery.
        if (![galleryPath isEqualToString:videoURL.path]) {
            [[NSFileManager defaultManager] removeItemAtURL:videoURL error:nil];
        }
        [weakSelf endMediaWork];
        NSString *title = nil;
        NSString *message = nil;
        EZGallerySaveResultText(galleryPath, error, &title, &message);
        EZPresentGalleryMediaMessage(weakSelf, title, message);
    }];
}

- (void)convertGIFToVideoTapped {
    if (!self.filePath.length) return;
    // The converted video saves to Photos: a video export, purchase
    // required before the work starts, not after it.
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireVideoExportGateWithPresenter:self
                                    proceed:^{ [weakSelf convertGIFToVideoNow]; }];
}

- (void)convertGIFToVideoNow {
    if (!self.filePath.length) return;
    if (![self beginMediaWorkWithTitle:NSLocalizedString(@"EZMedia.ConvertGIFToVideo", nil)]) return;
    __weak typeof(self) weakSelf = self;
    [EZFileConvertTools convertGIFToVideoAtURL:[NSURL fileURLWithPath:self.filePath]
                                    completion:^(NSURL *outputURL, NSError *error) {
        if (outputURL) {
            [weakSelf saveConvertedVideo:outputURL];
        } else {
            [weakSelf endMediaWork];
            EZPresentGalleryMediaMessage(weakSelf,
                NSLocalizedString(@"EZMedia.CouldNotConvertGIF", nil),
                error.localizedDescription
                    ?: NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil));
        }
    }];
}

- (void)addSoundToGIFTapped {
    if (!self.filePath.length || _mediaWorkInFlight) return;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireVideoExportGateWithPresenter:self
                                    proceed:^{ [weakSelf addSoundToGIFNow]; }];
}

- (void)addSoundToGIFNow {
    if (!self.filePath.length || _mediaWorkInFlight) return;
    NSString *gifPath = self.filePath;
    __weak typeof(self) weakSelf = self;
    EZGallerySoundPickerViewController *picker = [EZGallerySoundPickerViewController new];
    picker.onPickSound = ^(NSURL *soundURL) {
        if (![weakSelf beginMediaWorkWithTitle:NSLocalizedString(@"EZMedia.AddSound", nil)]) return;
        [EZFileConvertTools addSoundAtURL:soundURL
                               toGIFAtURL:[NSURL fileURLWithPath:gifPath]
                               completion:^(NSURL *outputURL, NSError *error) {
            if (outputURL) {
                [weakSelf saveConvertedVideo:outputURL];
            } else {
                [weakSelf endMediaWork];
                EZPresentGalleryMediaMessage(weakSelf,
                    NSLocalizedString(@"EZMedia.CouldNotAddSound", nil),
                    error.localizedDescription
                        ?: NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil));
            }
        }];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)downloadTapped {
    if (!self.image) return;
    _downloadButton.enabled = NO;
    if (EZFileIsAnimatedGIF(self.filePath)) {
        // Write the original file: saving the decoded UIImage would
        // keep only the first frame.
        NSString *path = self.filePath;
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetCreationRequest *request =
                [PHAssetCreationRequest creationRequestForAsset];
            [request addResourceWithType:PHAssetResourceTypePhoto
                                 fileURL:[NSURL fileURLWithPath:path]
                                 options:nil];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self image:nil
                    didFinishSavingWithError:success ? nil : error
                                 contextInfo:NULL];
            });
        }];
        return;
    }
    UIImageWriteToSavedPhotosAlbum(self.image, self,
        @selector(image:didFinishSavingWithError:contextInfo:), NULL);
}

- (void)showImageSettings {
    EZImageSettingsViewController *settings = [EZImageSettingsViewController new];
    settings.modelIdentifier = @"gpt-image-2.5-sunburst";
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)image:(UIImage *)image didFinishSavingWithError:(NSError *)error
 contextInfo:(void *)contextInfo {
    _downloadButton.enabled = YES;
    NSString *symbolName = error ? @"exclamationmark.triangle" : @"checkmark";
    [_downloadButton setImage:[UIImage systemImageNamed:symbolName] forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self->_downloadButton setImage:[UIImage systemImageNamed:@"arrow.down.to.line"]
                                forState:UIControlStateNormal];
    });
}

// The reference card follows the source image's orientation.  A portrait
// original therefore remains a portrait card instead of being forced into a
// landscape slot and losing its top/bottom to an aspect-fill crop.
- (CGRect)originalCardRectInImageArea:(CGRect)imageArea border:(CGFloat)border {
    CGSize originalSize = _originalImageForShare.size;
    if (originalSize.width <= 0 || originalSize.height <= 0) return CGRectZero;
    CGFloat aspect = originalSize.width / originalSize.height;
    CGFloat maxWidth = MIN(CGRectGetWidth(imageArea) * 0.31, 300.0);
    CGFloat maxHeight = MIN(CGRectGetHeight(imageArea) * 0.34, 300.0);
    CGFloat cardWidth = maxWidth;
    CGFloat cardHeight = cardWidth / aspect;
    if (cardHeight > maxHeight) {
        cardHeight = maxHeight;
        cardWidth = cardHeight * aspect;
    }
    CGFloat cardInset = border * 1.25;
    return CGRectMake(CGRectGetMaxX(imageArea) - cardWidth - cardInset,
                      CGRectGetMaxY(imageArea) - cardHeight - cardInset,
                      cardWidth, cardHeight);
}

// Exports a self-contained presentation image without altering the original
// gallery asset.  Attachments that have no recorded generation prompt simply
// omit the bottom prompt card.
- (UIImage *)shareImageWithBranding {
    return [self shareImageWithBrandingForImage:self.image showOriginalCard:_hasEditedImage];
}

- (UIImage *)shareImageWithBrandingForImage:(UIImage *)source showOriginalCard:(BOOL)showOriginalCard {
    if (!source || source.size.width <= 0 || source.size.height <= 0) return nil;

    NSString *prompt = [self.imagePrompt
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    CGFloat width = source.size.width;
    CGFloat border = MAX(12.0, width * 0.022);
    CGFloat headerHeight = MAX(58.0, width * 0.095);
    UIFont *captionFont = [UIFont systemFontOfSize:MAX(14.0, width * 0.024)
                                             weight:UIFontWeightMedium];
    NSMutableParagraphStyle *captionStyle = [[NSMutableParagraphStyle alloc] init];
    captionStyle.alignment = NSTextAlignmentCenter;
    captionStyle.lineBreakMode = NSLineBreakByWordWrapping;
    NSDictionary *captionAttributes = @{
        NSFontAttributeName: captionFont,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.93 alpha:1],
        NSParagraphStyleAttributeName: captionStyle
    };
    CGFloat captionWidth = width - border * 2.0 - 36.0;
    CGRect captionBounds = prompt.length ? [prompt boundingRectWithSize:CGSizeMake(captionWidth, CGFLOAT_MAX)
                                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                               attributes:captionAttributes
                                                                  context:nil] : CGRectZero;
    // Allocate exactly the height the caption needs.  This deliberately does
    // not truncate long edit prompts in a branded export.
    CGFloat promptHeight = prompt.length ? MAX(62.0, ceil(CGRectGetHeight(captionBounds)) + 28.0) : 0.0;
    CGSize outputSize = CGSizeMake(width, source.size.height + headerHeight + promptHeight + border * 2.0);

    UIGraphicsBeginImageContextWithOptions(outputSize, YES, source.scale);
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGRect outputRect = (CGRect){ .origin = CGPointZero, .size = outputSize };
    NSArray *colors = @[
        (id)[UIColor colorWithRed:0.08 green:0.86 blue:0.77 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.31 green:0.38 blue:1.00 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.88 green:0.24 blue:0.92 alpha:1].CGColor
    ];
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGGradientRef gradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, NULL);
    CGContextDrawLinearGradient(context, gradient, CGPointMake(0, 0),
                                CGPointMake(outputSize.width, outputSize.height), 0);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(colorSpace);

    CGRect innerRect = CGRectInset(outputRect, border, border);
    [[UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1] setFill];
    UIRectFill(innerRect);

    NSDictionary *brandAttributes = @{
        NSFontAttributeName: [UIFont fontWithName:@"AvenirNext-DemiBoldItalic"
                                              size:MAX(19.0, width * 0.040)] ?: [UIFont boldSystemFontOfSize:22],
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSKernAttributeName: @(0.8)
    };
    // The brand treatment: "EZ" in gold, the rest white — the same
    // wordmark as the drawer and login screens.
    NSMutableAttributedString *brandText = [[NSMutableAttributedString alloc]
        initWithString:@"EZCompleteAI" attributes:brandAttributes];
    [brandText addAttribute:NSForegroundColorAttributeName
                      value:[EZTheme goldColor]
                      range:NSMakeRange(0, 2)];
    [brandText drawAtPoint:CGPointMake(border * 2.0, border + (headerHeight - 28.0) / 2.0)];

    CGRect imageArea = CGRectMake(border, border + headerHeight, width - border * 2.0, source.size.height);
    [source drawInRect:imageArea];

    if (prompt.length) {
        CGRect promptRect = CGRectMake(border, CGRectGetMaxY(imageArea), width - border * 2.0, promptHeight);
        [[UIColor colorWithWhite:1 alpha:0.075] setFill];
        UIRectFill(promptRect);
        [prompt drawInRect:CGRectInset(promptRect, 18.0, 14.0)
             withAttributes:captionAttributes];
    }

    // For an AI-edited result, keep a small, clearly labelled reference to
    // the image the edit began with.  It is part of the exported image only;
    // the gallery's original asset remains untouched.
    if (showOriginalCard && _originalImageForShare) {
        CGRect cardRect = [self originalCardRectInImageArea:imageArea border:border];
        UIBezierPath *outerPath = [UIBezierPath bezierPathWithRoundedRect:cardRect cornerRadius:12.0];
        CGContextSaveGState(context);
        [outerPath addClip];
        NSArray *cardColors = @[
            (id)[UIColor colorWithRed:0.08 green:0.86 blue:0.77 alpha:1].CGColor,
            (id)[UIColor colorWithRed:0.31 green:0.38 blue:1.00 alpha:1].CGColor,
            (id)[UIColor colorWithRed:0.88 green:0.24 blue:0.92 alpha:1].CGColor
        ];
        CGColorSpaceRef cardColorSpace = CGColorSpaceCreateDeviceRGB();
        CGGradientRef cardGradient = CGGradientCreateWithColors(cardColorSpace,
                                                                  (__bridge CFArrayRef)cardColors, NULL);
        CGContextDrawLinearGradient(context, cardGradient, cardRect.origin,
                                    CGPointMake(CGRectGetMaxX(cardRect), CGRectGetMaxY(cardRect)), 0);
        CGGradientRelease(cardGradient);
        CGColorSpaceRelease(cardColorSpace);
        CGContextRestoreGState(context);

        CGRect innerCard = CGRectInset(cardRect, 4.0, 4.0);
        UIBezierPath *innerPath = [UIBezierPath bezierPathWithRoundedRect:innerCard cornerRadius:9.0];
        CGContextSaveGState(context);
        [innerPath addClip];
        [[UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1] setFill];
        UIRectFill(innerCard);
        CGRect originalRect = EZAspectFitRect(_originalImageForShare.size, innerCard);
        [_originalImageForShare drawInRect:originalRect];
        CGContextRestoreGState(context);

        NSDictionary *originalLabelAttributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:MAX(9.0, width * 0.014) weight:UIFontWeightBold],
            NSForegroundColorAttributeName: [UIColor whiteColor],
            NSKernAttributeName: @(0.6)
        };
        [NSLocalizedString(@"EZGallery.Original", nil) drawAtPoint:CGPointMake(CGRectGetMinX(cardRect) + 9.0,
                                               CGRectGetMinY(cardRect) + 8.0)
                    withAttributes:originalLabelAttributes];
    }

    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return result;
}

- (void)deleteTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZGallery.DeletePhoto", nil)
                         message:NSLocalizedString(@"EZGallery.ThisWillPermanentlyRemoveThePhoto", nil)
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZGallery.Delete", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *_) {
        NSError *err;
        [[NSFileManager defaultManager] removeItemAtPath:self.filePath error:&err];
        if (self.onDeleted) self.onDeleted();
        [self dismiss];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZGallery.Cancel", nil)
                                              style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = _deleteButton;
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)dismiss {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)dismissAllTheWay {
    // Dismiss the whole gallery sheet so the chat window is visible
    UIViewController *root = self.navigationController.presentingViewController;
    [root dismissViewControllerAnimated:YES completion:nil];
}

@end

// ── Gallery VC ────────────────────────────────────────────────────────────────

@interface EZPhotoGalleryViewController () <UICollectionViewDelegate,
                                             UICollectionViewDataSource,
                                             UICollectionViewDelegateFlowLayout,
                                             PHPickerViewControllerDelegate,
                                             UIDocumentPickerDelegate>
@property (nonatomic, strong) UICollectionView      *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) NSMutableArray<NSString *> *filePaths;
@property (nonatomic, strong) NSArray<NSString *> *allFilePaths;
@property (nonatomic, strong) NSDictionary<NSNumber *, NSArray<NSString *> *> *folderPaths;
@property (nonatomic, assign) EZGalleryFolder selectedFolder;
@property (nonatomic, assign) BOOL showingFolderList;
@property (nonatomic, strong) UISegmentedControl *libraryFoldersControl;
@property (nonatomic, strong) UIBarButtonItem *closeBarItem;
@property (nonatomic, strong) UIBarButtonItem *addBarItem;
@property (nonatomic, strong) UIBarButtonItem *folderBackBarItem;
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *thumbnailCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *videoDurationCache;
@property (nonatomic, strong) NSOperationQueue      *loadQueue;
@property (nonatomic, strong) NSOperationQueue      *fileIndexQueue;
@property (nonatomic, assign) NSUInteger             fileIndexGeneration;
@property (nonatomic, strong) AVPlayerViewController *videoPlayerViewController;
@property (nonatomic, copy) NSString *previewedVideoPath;
@property (nonatomic, assign) BOOL                   hasLoadedFilePaths;
@property (nonatomic, strong) NSArray<NSString *>   *lastAppliedPaths;
@property (nonatomic, strong) NSArray<NSString *>   *lastFullListing;
@property (nonatomic, assign) NSInteger              columnCount;
@property (nonatomic, strong) UILabel               *emptyLabel;
@property (nonatomic, strong) UILabel               *countLabel;
@property (nonatomic, strong) UILabel               *headerTitleLabel;
@property (nonatomic, strong) UIBarButtonItem       *selectButton;
@property (nonatomic, strong) UIBarButtonItem       *selectionMenuButton;
@property (nonatomic, strong) UIView                *selectionActionOverlay;
@property (nonatomic, strong) UIView                *musicAudioPromptOverlay;
@property (nonatomic, assign) BOOL                   selectingPhotos;
@property (nonatomic, strong) UIButton              *selectionTrashButton;
@property (nonatomic, copy) NSArray<NSString *>     *musicVideoSourcePaths;
@property (nonatomic, assign) BOOL                   awaitingElevenVideoMusic;
@property (nonatomic, assign) BOOL                   musicVideoLyricSync;
// Per-item watermark choice for the music video being made.
// Reset for every item; never persisted or applied automatically.
@property (nonatomic, assign) BOOL                   musicVideoRemoveWatermark;
@property (nonatomic, strong) UIView                 *musicRenderingOverlay;
@property (nonatomic, strong) UIVisualEffectView     *musicRenderingBlur;
@property (nonatomic, strong) UIActivityIndicatorView *musicRenderingSpinner;
@property (nonatomic, strong) CAGradientLayer        *musicWaveLayer;
@property (nonatomic, assign) BOOL                   mediaWorkInFlight;
@property (nonatomic, strong) UIView                 *mediaProgressOverlay;
@end


// A minimal song list for the music-video audio prompt: the AI songs kept
// on this device, newest first. Picking one hands its file URL back and
// the gallery renders the video with it.
@interface EZGallerySongPickerViewController : UITableViewController
@property (nonatomic, copy, nullable) void (^onPickSong)(NSURL *songURL);
@end

@implementation EZGallerySongPickerViewController {
    NSArray<NSDictionary *> *_songs;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZGallery.AiMusicLibrary", nil);
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(cancelTapped)];
    NSMutableArray<NSDictionary *> *songs = [NSMutableArray array];
    EZMusicLibraryManager *manager = [EZMusicLibraryManager sharedManager];
    for (NSString *entryID in [manager localSongEntryIDs].reverseObjectEnumerator) {
        NSURL *url = [manager localSongURLForEntryID:entryID];
        if (!url) continue;
        NSDictionary *record = [manager localSongRecordForEntryID:entryID];
        NSString *title = [record[@"title"] isKindOfClass:NSString.class] && [record[@"title"] length]
            ? record[@"title"] : @"Untitled song";
        [songs addObject:@{ @"title": title, @"url": url }];
    }
    _songs = [songs copy];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_songs.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SongCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"SongCell"];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.text = _songs[(NSUInteger)indexPath.row][@"title"];
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.imageView.image = [UIImage systemImageNamed:@"music.note"];
    cell.imageView.tintColor = [UIColor colorWithRed:0.38 green:0.72 blue:1.0 alpha:1.0];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSURL *url = _songs[(NSUInteger)indexPath.row][@"url"];
    void (^handler)(NSURL *) = self.onPickSong;
    [self dismissViewControllerAnimated:YES completion:^{ if (handler) handler(url); }];
}

@end


@implementation EZGallerySoundPickerViewController {
    NSArray<NSDictionary *> *_sounds;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZMedia.ChooseSound", nil);
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(cancelTapped)];
    NSMutableArray<NSDictionary *> *sounds = [NSMutableArray array];
    EZSoundLibraryManager *manager = [EZSoundLibraryManager sharedManager];
    for (EZSoundManifestEntry *entry in [manager allSoundsSortedByDateDescending]) {
        NSURL *url = [manager absoluteURLForEntry:entry];
        if (!url) continue;
        NSString *title = [entry.metadata[@"title"] isKindOfClass:NSString.class]
            ? entry.metadata[@"title"] : nil;
        if (!title.length) title = entry.preview.length ? entry.preview : entry.prompt;
        if (!title.length) title = NSLocalizedString(@"EZMedia.UntitledSound", nil);
        [sounds addObject:@{ @"title": title, @"url": url }];
    }
    _sounds = [sounds copy];
    // Long sound titles wrap to a second line at full size; rows size
    // to their text instead of clipping it.
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44.0;
    self.tableView.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    if (!_sounds.count) {
        UILabel *empty = [[UILabel alloc] init];
        empty.numberOfLines = 0;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.text = NSLocalizedString(@"EZMedia.NoSoundsYet", nil);
        empty.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
        empty.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        self.tableView.backgroundView = empty;
    }
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_sounds.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SoundCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                             reuseIdentifier:@"SoundCell"];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.text = _sounds[(NSUInteger)indexPath.row][@"title"];
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.textLabel.numberOfLines = 0;
    cell.imageView.image = [UIImage systemImageNamed:@"waveform"];
    cell.imageView.tintColor = [UIColor colorWithRed:0.38 green:0.72 blue:1.0 alpha:1.0];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSURL *url = _sounds[(NSUInteger)indexPath.row][@"url"];
    void (^handler)(NSURL *) = self.onPickSound;
    [self dismissViewControllerAnimated:YES completion:^{ if (handler) handler(url); }];
}

@end

@implementation EZPhotoGalleryViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    EZPinPhotoNavigationSheet(self.navigationController);
    self.columnCount = kDefaultColumns;
    self.filePaths   = [NSMutableArray array];
    self.allFilePaths = @[];
    self.folderPaths = @{};
    self.selectedFolder = EZGalleryFolderAll;
    self.showingFolderList = NO;
    self.thumbnailCache = EZGallerySharedThumbnailCache();
    self.videoDurationCache = [NSMutableDictionary dictionary];
    self.loadQueue = [[NSOperationQueue alloc] init];
    self.loadQueue.maxConcurrentOperationCount = 4;
    self.loadQueue.qualityOfService = NSQualityOfServiceUserInitiated;
    self.fileIndexQueue = [[NSOperationQueue alloc] init];
    self.fileIndexQueue.maxConcurrentOperationCount = 1;
    self.fileIndexQueue.qualityOfService = NSQualityOfServiceUserInitiated;

    [self styleNavBar];
    [self setupCollectionView];
    [self setupEmptyState];
    [self setupPinchGesture];
    [self setupSelectionTrashButton];
    if (self.chatAttachmentSelectionMode) {
        self.selectingPhotos = YES;
        if (self.chatAttachmentSelectionLimit == 0) self.chatAttachmentSelectionLimit = 15;
        [self updateSelectionControls];
    }
    if (self.musicVideoPickMode) {
        self.selectingPhotos = YES;
        [self updateSelectionControls];
    }
    // Paint the previous listing at once instead of a blank Library;
    // loadFilePaths reconciles it against the directory right after.
    if (gEZGallerySharedIndexCache.count) {
        [self applyFilePaths:gEZGallerySharedIndexCache];
    }
    [[EZPhotoGalleryAnalysisService sharedService] retryQueuedAnalyses];
    [self loadFilePaths];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Includes edits saved by a pushed detail controller without requiring it
    // to mutate the gallery's data source directly.
    // viewDidLoad already begins the first index pass. Starting another one
    // here used to double the launch work before the sheet was even visible.
    if (self.hasLoadedFilePaths) [self loadFilePaths];
    [[EZPhotoGalleryAnalysisService sharedService] retryQueuedAnalyses];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Becoming visible again with nothing presented means the video
    // player was dismissed. Dismissal alone does not pause an AVPlayer,
    // so stop the stored one here: a leftover player keeps sounding
    // after its screen is gone and doubles up, out of sync, when the
    // same video is opened again.
    if (!self.presentedViewController) [self stopGalleryVideoPlayer];
}

- (void)stopGalleryVideoPlayer {
    [self.videoPlayerViewController.player pause];
    self.videoPlayerViewController.player = nil;
    self.videoPlayerViewController = nil;
}

- (void)dealloc {
    // The whole gallery going away mid-playback stops the video too.
    [_videoPlayerViewController.player pause];
}

- (void)styleNavBar {
    // The title lives in a full-width header row under the nav bar, not in
    // the bar itself: close + plus on the leading side and count/Select (or
    // ellipsis/Done while selecting) on the trailing side squeeze the
    // centered nav title until it truncates ("Photo G…"). The header row
    // gives the title the whole width at full size, wrapping to a second
    // line instead of shrinking when a locale runs long.
    // Music-video pick mode has no title: the Make Video button already
    // says it.
    self.title = nil;
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    NSString *headerTitle = self.chatAttachmentSelectionMode
        ? @"Attach from Gallery"
        : (self.musicVideoPickMode ? nil : NSLocalizedString(@"EZGallery.Title", nil));
    self.headerTitleLabel = [[UILabel alloc] init];
    self.headerTitleLabel.text = headerTitle;
    self.headerTitleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    self.headerTitleLabel.textColor = [UIColor whiteColor];
    self.headerTitleLabel.textAlignment = NSTextAlignmentCenter;
    self.headerTitleLabel.numberOfLines = 0;
    self.headerTitleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.headerTitleLabel.adjustsFontSizeToFitWidth = NO;
    self.headerTitleLabel.hidden = headerTitle.length == 0;
    self.headerTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.headerTitleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.headerTitleLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.headerTitleLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.headerTitleLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
    ]];

    // Library / Folders switch, stock Photos style: Library is the whole
    // grid, Folders is the album grid, and opening a folder keeps the
    // Folders segment selected with a back chevron in the nav bar.
    self.libraryFoldersControl = [[UISegmentedControl alloc] initWithItems:@[
        NSLocalizedString(@"EZGallery.Library", nil),
        NSLocalizedString(@"EZGallery.Folders", nil),
    ]];
    self.libraryFoldersControl.selectedSegmentIndex = 0;
    self.libraryFoldersControl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.libraryFoldersControl.selectedSegmentTintColor = [EZTheme goldColor];
    [self.libraryFoldersControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [self.libraryFoldersControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.08 green:0.07 blue:0.16 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
    } forState:UIControlStateSelected];
    [self.libraryFoldersControl addTarget:self action:@selector(libraryFoldersChanged:)
                         forControlEvents:UIControlEventValueChanged];
    self.libraryFoldersControl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.libraryFoldersControl];
    [NSLayoutConstraint activateConstraints:@[
        [self.libraryFoldersControl.topAnchor constraintEqualToAnchor:self.headerTitleLabel.bottomAnchor constant:10],
        [self.libraryFoldersControl.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.libraryFoldersControl.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.libraryFoldersControl.heightAnchor constraintEqualToConstant:36],
    ]];

    self.navigationController.navigationBar.standardAppearance   = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.tintColor = [EZTheme goldColor];

    // The leading + imports images. Files exposes installed providers such as
    // Dropbox, Box, Google Drive, and any cloud-photo app with Files support.
    UIBarButtonItem *addItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"plus"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(addPhotosTapped)];
    addItem.tintColor = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];

    UIBarButtonItem *closeItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self
                             action:@selector(closeTapped)];
    closeItem.tintColor = [UIColor colorWithWhite:0.65 alpha:1];
    // Keep dismissal at the leading edge; adding photos follows immediately to
    // its right, matching the requested gallery navigation order. Inside a
    // folder a back chevron leads, returning to the folder grid.
    self.closeBarItem = closeItem;
    self.addBarItem = addItem;
    self.folderBackBarItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"chevron.backward"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(folderBackTapped)];
    self.folderBackBarItem.tintColor = [EZTheme goldColor];
    self.folderBackBarItem.accessibilityLabel = NSLocalizedString(@"EZGallery.Folders", nil);
    self.navigationItem.leftBarButtonItems = @[closeItem, addItem];

    // Count label plus an explicit multi-select entry point.
    self.countLabel = [[UILabel alloc] init];
    self.countLabel.adjustsFontSizeToFitWidth = YES;
    self.countLabel.minimumScaleFactor = 0.5;
    self.countLabel.font      = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.countLabel.textColor = [UIColor colorWithWhite:0.5 alpha:1];
    UIBarButtonItem *countItem = [[UIBarButtonItem alloc] initWithCustomView:self.countLabel];
    self.selectButton = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"EZGallery.Select", nil)
                style:UIBarButtonItemStylePlain target:self action:@selector(selectTapped)];
    self.navigationItem.rightBarButtonItems = @[self.selectButton, countItem];
}

- (void)setupCollectionView {
    self.layout = [[UICollectionViewFlowLayout alloc] init];
    self.layout.minimumInteritemSpacing = kCellSpacing;
    self.layout.minimumLineSpacing      = kCellSpacing;
    self.layout.sectionInset            = UIEdgeInsetsZero;

    self.collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds
                                             collectionViewLayout:self.layout];
    self.collectionView.backgroundColor  = [EZTheme chatBackgroundColor];
    self.collectionView.delegate         = self;
    self.collectionView.dataSource       = self;
    self.collectionView.alwaysBounceVertical = YES;
    self.collectionView.allowsMultipleSelection = YES;
    [self.collectionView registerClass:[EZGalleryCell class] forCellWithReuseIdentifier:kGalleryCellID];
    [self.collectionView registerClass:[EZGalleryFolderCell class]
            forCellWithReuseIdentifier:kGalleryFolderCellID];
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.collectionView];
    // Grid starts below the header title row (hidden in music-video pick
    // mode, where its height collapses to zero).
    [NSLayoutConstraint activateConstraints:@[
        [self.collectionView.topAnchor constraintEqualToAnchor:self.libraryFoldersControl.bottomAnchor constant:8],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

- (void)setupEmptyState {
    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.adjustsFontSizeToFitWidth = YES;
    self.emptyLabel.minimumScaleFactor = 0.5;
    self.emptyLabel.text          = NSLocalizedString(@"EZGallery.NoMediaYetNimagesGifsAnd", nil);
    self.emptyLabel.numberOfLines = 2;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.font          = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    self.emptyLabel.textColor     = [EZTheme secondaryTextColor];
    self.emptyLabel.hidden        = YES;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.emptyLabel.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor
                                                              constant:-60],
    ]];
}

- (void)setupPinchGesture {
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePinch:)];
    [self.collectionView addGestureRecognizer:pinch];
}

// ── File loading ──────────────────────────────────────────────────────────────

- (NSString *)attachmentsPath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:kPhotoGalleryDir];
}

- (void)migrateLegacyGalleryImagesIfNeeded {
    static NSString *const kGalleryMigrationKey = @"EZPhotoGalleryMigratedLegacyImages";
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kGalleryMigrationKey]) return;

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *legacyDirectory = [docs stringByAppendingPathComponent:kLegacyAttachmentsDir];
    NSArray<NSString *> *legacyFiles = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:legacyDirectory error:nil] ?: @[];
    NSSet<NSString *> *imageExtensions = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic", @"gif", @"webp", @"tiff", @"bmp"]];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in legacyFiles) {
        if (![imageExtensions containsObject:name.pathExtension.lowercaseString]) continue;
        NSString *legacyPath = [legacyDirectory stringByAppendingPathComponent:name];
        NSString *galleryPath = [[self attachmentsPath] stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:galleryPath]) {
            // Copy first: old thread records can still contain the legacy
            // absolute path. New image writes never enter this directory.
            [fm copyItemAtPath:legacyPath toPath:galleryPath error:nil];
        }
    }
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kGalleryMigrationKey];
}

- (void)loadFilePaths {
    // Directory enumeration, legacy migration, and especially content hashing
    // must never run in viewDidLoad on the main thread. The old implementation
    // synchronously mapped and hashed every image on every launch, which made a
    // gallery with a few large images appear to hang for many seconds.
    if (self.hasLoadedFilePaths && self.lastFullListing.count) {
        NSArray<NSString *> *names = [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:[self attachmentsPath] error:nil] ?: @[];
        NSMutableSet<NSString *> *current = [NSMutableSet setWithArray:names];
        NSMutableSet<NSString *> *previous = [NSMutableSet set];
        for (NSString *path in self.lastFullListing) [previous addObject:path.lastPathComponent];
        if ([current isEqualToSet:previous]) return;
    }
    self.fileIndexGeneration += 1;
    NSUInteger generation = self.fileIndexGeneration;
    [self.fileIndexQueue cancelAllOperations];

    __weak typeof(self) weakSelf = self;
    __block __weak NSBlockOperation *weakOperation;
    NSBlockOperation *operation = [NSBlockOperation blockOperationWithBlock:^{
        NSBlockOperation *indexOperation = weakOperation;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || indexOperation.isCancelled) return;

        NSString *directory = [strongSelf attachmentsPath];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

        // Publish the cheap filename/metadata index first. Cells can begin
        // direct thumbnail decoding immediately instead of waiting for a full
        // SHA-256 pass over every original image. Known duplicates are
        // already dropped here from the cached digests alone, so the first
        // paint is not the raw duplicated list.
        NSArray<NSString *> *initialPaths = [strongSelf sortedMediaPathsInDirectory:directory];
        strongSelf.lastFullListing = initialPaths;
        NSArray<NSString *> *initialDeduped = [strongSelf cacheOnlyDeduplicatedPathsFromPaths:initialPaths];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) liveSelf = weakSelf;
            if (!liveSelf || generation != liveSelf.fileIndexGeneration) return;
            if ([initialDeduped isEqualToArray:liveSelf.lastAppliedPaths]) return;
            [liveSelf applyFilePaths:initialDeduped];
        });

        if (indexOperation.isCancelled) return;
        [strongSelf migrateLegacyGalleryImagesIfNeeded];
        if (indexOperation.isCancelled) return;

        NSArray<NSString *> *allPaths = [strongSelf sortedMediaPathsInDirectory:directory];
        strongSelf.lastFullListing = allPaths;
        NSArray<NSString *> *deduplicatedPaths = [strongSelf deduplicatedPathsFromPaths:allPaths
                                                               cancellationOperation:indexOperation];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) liveSelf = weakSelf;
            if (!liveSelf || generation != liveSelf.fileIndexGeneration) return;
            if ([deduplicatedPaths isEqualToArray:liveSelf.lastAppliedPaths]) return;
            [liveSelf applyFilePaths:deduplicatedPaths];
        });
    }];
    weakOperation = operation;
    [self.fileIndexQueue addOperation:operation];
}

- (NSArray<NSString *> *)sortedMediaPathsInDirectory:(NSString *)directory {
    NSArray<NSString *> *imageExts = @[@"jpg", @"jpeg", @"png", @"heic", @"gif", @"webp", @"tiff", @"bmp"];
    NSArray<NSString *> *videoExts = @[@"mov", @"mp4", @"m4v", @"avi"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *all = [fm contentsOfDirectoryAtPath:directory error:nil] ?: @[];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDate *> *modificationDates = [NSMutableDictionary dictionary];

    for (NSString *name in all) {
        NSString *extension = name.pathExtension.lowercaseString;
        if (![imageExts containsObject:extension] && ![videoExts containsObject:extension]) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil];
        modificationDates[path] = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        [paths addObject:path];
    }

    [paths sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [modificationDates[b] compare:modificationDates[a]];
    }];
    return paths;
}

// Drops duplicates whose digests are already cached, without hashing
// anything. A file with no cached digest passes through; the full pass
// below hashes it and decides.
- (NSArray<NSString *> *)cacheOnlyDeduplicatedPathsFromPaths:(NSArray<NSString *> *)paths {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:kGalleryDigestCacheDefaultsKey] ?: @{};
    NSMutableSet<NSString *> *seenDigests = [NSMutableSet set];
    NSMutableArray<NSString *> *uniquePaths = [NSMutableArray array];
    for (NSString *path in paths) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil] ?: @{};
        NSNumber *size = attributes[NSFileSize] ?: @0;
        NSDate *modified = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        NSString *fingerprint = [NSString stringWithFormat:@"%@|%.6f", size, modified.timeIntervalSince1970];
        NSDictionary *entry = stored[path];
        NSString *digest = [entry[@"fingerprint"] isEqualToString:fingerprint] ? entry[@"digest"] : nil;
        if (digest.length && [seenDigests containsObject:digest]) continue;
        if (digest.length) [seenDigests addObject:digest];
        [uniquePaths addObject:path];
    }
    return uniquePaths;
}

- (NSArray<NSString *> *)deduplicatedPathsFromPaths:(NSArray<NSString *> *)paths
                               cancellationOperation:(NSOperation *)operation {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:kGalleryDigestCacheDefaultsKey] ?: @{};
    NSMutableDictionary<NSString *, NSDictionary *> *cache = [stored mutableCopy];
    NSMutableSet<NSString *> *seenDigests = [NSMutableSet set];
    NSMutableSet<NSString *> *livePaths = [NSMutableSet setWithArray:paths];
    NSMutableArray<NSString *> *uniquePaths = [NSMutableArray array];

    NSUInteger newlyHashed = 0;
    for (NSString *path in paths) {
        if (operation.isCancelled) {
            [[NSUserDefaults standardUserDefaults] setObject:cache forKey:kGalleryDigestCacheDefaultsKey];
            return paths;
        }
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil] ?: @{};
        NSNumber *size = attributes[NSFileSize] ?: @0;
        NSDate *modified = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        NSString *fingerprint = [NSString stringWithFormat:@"%@|%.6f", size, modified.timeIntervalSince1970];
        NSDictionary *entry = cache[path];
        NSString *digest = [entry[@"fingerprint"] isEqualToString:fingerprint] ? entry[@"digest"] : nil;
        if (!digest.length) {
            digest = EZGalleryContentDigest(path);
            if (digest.length) {
                cache[path] = @{ @"fingerprint": fingerprint, @"digest": digest };
                newlyHashed += 1;
                if (newlyHashed % 16 == 0) {
                    [[NSUserDefaults standardUserDefaults] setObject:cache forKey:kGalleryDigestCacheDefaultsKey];
                }
            }
        }
        if (digest.length && [seenDigests containsObject:digest]) continue;
        if (digest.length) [seenDigests addObject:digest];
        [uniquePaths addObject:path];
    }

    for (NSString *path in cache.allKeys.copy) {
        if (![livePaths containsObject:path]) [cache removeObjectForKey:path];
    }
    [[NSUserDefaults standardUserDefaults] setObject:cache forKey:kGalleryDigestCacheDefaultsKey];
    return uniquePaths;
}

// ── Default folders ───────────────────────────────────────────────────────────
// Smart albums over the one gallery directory: nothing is moved or copied,
// membership is computed from the file type, the recorded origin in the
// gallery manifest, the saved image prompts, and (for items saved before
// origins existed) the file name.

- (NSArray<NSNumber *> *)folderIDs {
    // Chat attachment mode is images-only, so a Videos folder there would
    // always be empty; every other mode gets the full default set.
    if (self.chatAttachmentSelectionMode) {
        return @[@(EZGalleryFolderAll), @(EZGalleryFolderGIFs),
                 @(EZGalleryFolderGenerated), @(EZGalleryFolderAttached),
                 @(EZGalleryFolderEdited)];
    }
    return @[@(EZGalleryFolderAll), @(EZGalleryFolderGIFs), @(EZGalleryFolderVideos),
             @(EZGalleryFolderGenerated), @(EZGalleryFolderAttached),
             @(EZGalleryFolderEdited)];
}

- (NSString *)titleForFolder:(EZGalleryFolder)folder {
    switch (folder) {
        case EZGalleryFolderGIFs:      return NSLocalizedString(@"EZGallery.Folder.GIFs", nil);
        case EZGalleryFolderVideos:    return NSLocalizedString(@"EZGallery.Folder.Videos", nil);
        case EZGalleryFolderGenerated: return NSLocalizedString(@"EZGallery.Folder.Generated", nil);
        case EZGalleryFolderAttached:  return NSLocalizedString(@"EZGallery.Folder.Attached", nil);
        case EZGalleryFolderEdited:    return NSLocalizedString(@"EZGallery.Folder.Edited", nil);
        case EZGalleryFolderAll:
        default:                       return NSLocalizedString(@"EZGallery.Folder.AllMedia", nil);
    }
}

- (NSString *)iconNameForFolder:(EZGalleryFolder)folder {
    switch (folder) {
        case EZGalleryFolderGIFs:      return @"photo.stack";
        case EZGalleryFolderVideos:    return @"video";
        case EZGalleryFolderGenerated: return @"sparkles";
        case EZGalleryFolderAttached:  return @"paperclip";
        case EZGalleryFolderEdited:    return @"wand.and.stars";
        case EZGalleryFolderAll:
        default:                       return @"photo.on.rectangle.angled";
    }
}

- (NSDictionary<NSNumber *, NSArray<NSString *> *> *)folderPathsForPaths:(NSArray<NSString *> *)paths {
    NSMutableDictionary<NSNumber *, NSMutableArray<NSString *> *> *folders =
        [NSMutableDictionary dictionary];
    for (NSNumber *folderID in [self folderIDs]) folders[folderID] = [NSMutableArray array];

    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *manifestEntries =
        [[EZPhotoGalleryAnalysisService sharedService] manifestEntriesForPaths:paths];
    NSDictionary *prompts = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:kGalleryImagePromptsKey] ?: @{};
    NSSet<NSString *> *videoExtensions =
        [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi"]];

    for (NSString *path in paths) {
        NSString *extension = path.pathExtension.lowercaseString;
        BOOL isGIF = [extension isEqualToString:@"gif"];
        BOOL isVideo = [videoExtensions containsObject:extension];
        NSArray<NSString *> *origins = manifestEntries[path][@"origins"];
        if (![origins isKindOfClass:[NSArray class]]) origins = @[];
        NSString *nameOrigin = EZGalleryOriginForFileName(path.lastPathComponent);
        // A saved prompt means the image came out of generation or an AI
        // edit; the edit file-name markers are what tell the two apart for
        // items saved before origins were recorded.
        BOOL hasPrompt = [prompts[path] isKindOfClass:[NSString class]] &&
                         [prompts[path] length] > 0;
        BOOL edited = [origins containsObject:@"edited"] ||
                      [nameOrigin isEqualToString:@"edited"];
        BOOL generated = [origins containsObject:@"generated"] ||
                         [nameOrigin isEqualToString:@"generated"] ||
                         (hasPrompt && !edited);
        BOOL attached = [origins containsObject:@"attached"] ||
                        [nameOrigin isEqualToString:@"attached"];

        [folders[@(EZGalleryFolderAll)] addObject:path];
        if (isGIF) [folders[@(EZGalleryFolderGIFs)] addObject:path];
        if (isVideo && folders[@(EZGalleryFolderVideos)]) {
            [folders[@(EZGalleryFolderVideos)] addObject:path];
        }
        if (generated) [folders[@(EZGalleryFolderGenerated)] addObject:path];
        if (attached) [folders[@(EZGalleryFolderAttached)] addObject:path];
        if (edited) [folders[@(EZGalleryFolderEdited)] addObject:path];
    }
    return [folders copy];
}

- (void)applyFilePaths:(NSArray<NSString *> *)paths {
    self.lastAppliedPaths = [paths copy];
    gEZGallerySharedIndexCache = [paths copy];
    NSArray<NSString *> *allPaths = paths;
    if (self.chatAttachmentSelectionMode) {
        NSSet<NSString *> *imageExtensions = [NSSet setWithArray:
            @[@"jpg", @"jpeg", @"png", @"heic", @"gif", @"webp", @"tiff", @"bmp"]];
        NSMutableArray<NSString *> *imagesOnly = [NSMutableArray array];
        for (NSString *path in paths) {
            if ([imageExtensions containsObject:path.pathExtension.lowercaseString]) [imagesOnly addObject:path];
        }
        allPaths = imagesOnly;
    }
    self.allFilePaths = allPaths;
    self.folderPaths = [self folderPathsForPaths:allPaths];
    self.hasLoadedFilePaths = YES;
    [self refreshDisplayedPaths];
    if (self.chatAttachmentSelectionMode) [self updateSelectionControls];
}

// Points the grid at the folder list or at one folder's items and keeps
// the header, nav items, count, and empty state in agreement.
- (void)refreshDisplayedPaths {
    NSArray<NSString *> *displayed = self.showingFolderList
        ? @[]
        : (self.folderPaths[@(self.selectedFolder)] ?: self.allFilePaths);
    self.filePaths = [displayed mutableCopy];

    BOOL inFolder = !self.showingFolderList &&
                    self.libraryFoldersControl.selectedSegmentIndex == 1;
    self.navigationItem.leftBarButtonItems = inFolder
        ? @[self.folderBackBarItem, self.closeBarItem, self.addBarItem]
        : @[self.closeBarItem, self.addBarItem];

    NSString *headerTitle = nil;
    if (self.showingFolderList) {
        headerTitle = NSLocalizedString(@"EZGallery.Folders", nil);
    } else if (inFolder) {
        headerTitle = [self titleForFolder:self.selectedFolder];
    } else if (self.chatAttachmentSelectionMode) {
        headerTitle = @"Attach from Gallery";
    } else if (!self.musicVideoPickMode) {
        headerTitle = NSLocalizedString(@"EZGallery.Title", nil);
    }
    self.headerTitleLabel.text = headerTitle;
    self.headerTitleLabel.hidden = headerTitle.length == 0;

    if (self.showingFolderList) {
        self.layout.sectionInset = UIEdgeInsetsMake(16, 16, 16, 16);
        self.layout.minimumInteritemSpacing = 16;
        self.layout.minimumLineSpacing = 20;
    } else {
        self.layout.sectionInset = UIEdgeInsetsZero;
        self.layout.minimumInteritemSpacing = kCellSpacing;
        self.layout.minimumLineSpacing = kCellSpacing;
    }
    [self.layout invalidateLayout];
    [self.collectionView reloadData];

    NSUInteger count = self.showingFolderList ? self.allFilePaths.count
                                              : displayed.count;
    self.countLabel.text = count == 0 ? @"" :
        [NSString stringWithFormat:@"%lu %@", (unsigned long)count,
                                   count == 1 ? @"item" : @"items"];
    if (self.showingFolderList || displayed.count > 0) {
        self.emptyLabel.hidden = YES;
    } else {
        self.emptyLabel.hidden = NO;
        self.emptyLabel.text = inFolder
            ? [NSString stringWithFormat:NSLocalizedString(@"EZGallery.FolderEmpty", nil),
                                         [self titleForFolder:self.selectedFolder]]
            : NSLocalizedString(@"EZGallery.NoMediaYetNimagesGifsAnd", nil);
    }
}

- (void)clearGridSelection {
    for (NSIndexPath *indexPath in self.collectionView.indexPathsForSelectedItems.copy) {
        [self.collectionView deselectItemAtIndexPath:indexPath animated:NO];
    }
}

- (void)libraryFoldersChanged:(UISegmentedControl *)control {
    [self clearGridSelection];
    if (control.selectedSegmentIndex == 0) {
        self.showingFolderList = NO;
        self.selectedFolder = EZGalleryFolderAll;
    } else {
        self.showingFolderList = YES;
    }
    [self refreshDisplayedPaths];
    [self.collectionView setContentOffset:CGPointMake(0, -self.collectionView.adjustedContentInset.top)
                                 animated:NO];
    [self updateSelectionControls];
}

- (void)folderBackTapped {
    [self clearGridSelection];
    self.showingFolderList = YES;
    [self refreshDisplayedPaths];
    [self updateSelectionControls];
}

- (void)openFolder:(EZGalleryFolder)folder {
    [self clearGridSelection];
    self.selectedFolder = folder;
    self.showingFolderList = NO;
    [self refreshDisplayedPaths];
    [self.collectionView setContentOffset:CGPointMake(0, -self.collectionView.adjustedContentInset.top)
                                 animated:NO];
    [self updateSelectionControls];
}

// ── Pinch to resize grid ──────────────────────────────────────────────────────

- (void)handlePinch:(UIPinchGestureRecognizer *)pinch {
    if (self.showingFolderList) return;
    static NSInteger startColumns;

    if (pinch.state == UIGestureRecognizerStateBegan) {
        startColumns = self.columnCount;
    }

    if (pinch.state == UIGestureRecognizerStateChanged ||
        pinch.state == UIGestureRecognizerStateEnded) {

        // Pinch out (scale > 1) → fewer columns (bigger cells)
        // Pinch in  (scale < 1) → more columns (smaller cells)
        NSInteger newCols = (NSInteger)round(startColumns / pinch.scale);
        newCols = MAX(kMinColumns, MIN(kMaxColumns, newCols));

        if (newCols != self.columnCount) {
            self.columnCount = newCols;
            [UIView animateWithDuration:0.2 animations:^{
                [self.collectionView performBatchUpdates:^{
                    [self.layout invalidateLayout];
                } completion:nil];
            }];

            // Haptic tick
            UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
                initWithStyle:UIImpactFeedbackStyleLight];
            [haptic impactOccurred];
        }
    }
}

// ── UICollectionView ──────────────────────────────────────────────────────────

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return self.showingFolderList ? (NSInteger)[self folderIDs].count
                                   : (NSInteger)self.filePaths.count;
}

- (CGSize)collectionView:(UICollectionView *)cv
                  layout:(UICollectionViewLayout *)layout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.showingFolderList) {
        CGFloat side = floor((cv.bounds.size.width - 48) / 2);
        return CGSizeMake(side, side + 58);
    }
    CGFloat total = cv.bounds.size.width - kCellSpacing * (self.columnCount - 1);
    CGFloat side  = floor(total / self.columnCount);
    return CGSizeMake(side, side);
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.showingFolderList) {
        EZGalleryFolder folder = (EZGalleryFolder)[self folderIDs][(NSUInteger)indexPath.item].integerValue;
        NSArray<NSString *> *paths = self.folderPaths[@(folder)] ?: @[];
        EZGalleryFolderCell *folderCell = [cv dequeueReusableCellWithReuseIdentifier:kGalleryFolderCellID
                                                                        forIndexPath:indexPath];
        NSString *coverPath = paths.firstObject;
        UIImage *cover = coverPath ? [self.thumbnailCache objectForKey:coverPath] : nil;
        [folderCell configureWithTitle:[self titleForFolder:folder]
                                 count:paths.count
                              iconName:[self iconNameForFolder:folder]
                                 cover:cover];
        if (coverPath && !cover) {
            CGFloat side = [self collectionView:cv layout:cv.collectionViewLayout
                         sizeForItemAtIndexPath:indexPath].width * UIScreen.mainScreen.scale;
            NSIndexPath *ip = indexPath;
            __weak typeof(self) weakSelf = self;
            [self.loadQueue addOperationWithBlock:^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                UIImage *thumb = [strongSelf thumbnailForPath:coverPath side:side];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (thumb) [strongSelf.thumbnailCache setObject:thumb forKey:coverPath
                        cost:(NSUInteger)(thumb.size.width * thumb.scale *
                                          thumb.size.height * thumb.scale * 4)];
                    UICollectionViewCell *visibleCell = [cv cellForItemAtIndexPath:ip];
                    if (strongSelf.showingFolderList &&
                        [visibleCell isKindOfClass:[EZGalleryFolderCell class]]) {
                        [(EZGalleryFolderCell *)visibleCell setCover:thumb];
                    }
                });
            }];
        }
        return folderCell;
    }
    EZGalleryCell *cell = [cv dequeueReusableCellWithReuseIdentifier:kGalleryCellID
                                                        forIndexPath:indexPath];
    NSString *path = self.filePaths[indexPath.item];
    UIImage  *cached = [self.thumbnailCache objectForKey:path];

    if (cached) {
        [cell setImage:cached];
    } else {
        [cell startShimmer];
        CGFloat side = [self collectionView:cv layout:cv.collectionViewLayout
                     sizeForItemAtIndexPath:indexPath].width * UIScreen.mainScreen.scale;

        NSIndexPath *ip = indexPath;
        [self.loadQueue addOperationWithBlock:^{
            UIImage *thumb = [self thumbnailForPath:path side:side];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (thumb) [self.thumbnailCache setObject:thumb forKey:path
                        cost:(NSUInteger)(thumb.size.width * thumb.scale *
                                          thumb.size.height * thumb.scale * 4)];
                // The grid may have switched to the folder list (or to a
                // different folder) while this thumbnail loaded, so the
                // cell now at this index path can be a folder cell, which
                // has no setImage:. Only paint a media cell that still
                // shows this exact path.
                UICollectionViewCell *visibleCell = [cv cellForItemAtIndexPath:ip];
                if (!self.showingFolderList &&
                    [visibleCell isKindOfClass:[EZGalleryCell class]] &&
                    ip.item >= 0 && ip.item < (NSInteger)self.filePaths.count &&
                    [self.filePaths[(NSUInteger)ip.item] isEqualToString:path]) {
                    [(EZGalleryCell *)visibleCell setImage:thumb];
                }
            });
        }];
    }
    if ([self isVideoPath:path]) {
        NSString *durationText = self.videoDurationCache[path];
        [cell setDurationText:durationText];
        if (!durationText.length) {
            NSIndexPath *ip = indexPath;
            __weak typeof(self) weakSelf = self;
            [self.loadQueue addOperationWithBlock:^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                [asset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
                    NSError *error = nil;
                    AVKeyValueStatus status = [asset statusOfValueForKey:@"duration" error:&error];
                    NSTimeInterval seconds = (status == AVKeyValueStatusLoaded) ? CMTimeGetSeconds(asset.duration) : 0;
                    NSString *text = (seconds > 0) ? [strongSelf formattedVideoDuration:seconds] : nil;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (text.length) strongSelf.videoDurationCache[path] = text;
                        UICollectionViewCell *visibleCell = [cv cellForItemAtIndexPath:ip];
                        if ([visibleCell isKindOfClass:[EZGalleryCell class]] &&
                            ip.item >= 0 && ip.item < (NSInteger)strongSelf.filePaths.count &&
                            [strongSelf.filePaths[(NSUInteger)ip.item] isEqualToString:path]) {
                            [(EZGalleryCell *)visibleCell setDurationText:text];
                        }
                    });
                }];
            }];
        }
    } else {
        [cell setDurationText:nil];
    }
    return cell;
}

- (BOOL)isVideoPath:(NSString *)path {
    return [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
}

- (NSString *)formattedVideoDuration:(NSTimeInterval)seconds {
    NSInteger total = (NSInteger)lround(seconds);
    NSInteger hours = total / 3600;
    NSInteger minutes = (total % 3600) / 60;
    NSInteger secs = total % 60;
    if (hours > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)hours, (long)minutes, (long)secs];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)minutes, (long)secs];
}

- (UIImage *)thumbnailForPath:(NSString *)path side:(CGFloat)side {
    NSString *ext = path.pathExtension.lowercaseString;
    if ([@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:ext]) {
        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]];
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(side, side);
        CGImageRef frame = [generator copyCGImageAtTime:kCMTimeZero actualTime:nil error:nil];
        UIImage *image = frame ? [UIImage imageWithCGImage:frame] : nil;
        if (frame) CGImageRelease(frame);
        return image;
    }

    // Ask ImageIO for a decoded thumbnail at the requested pixel size. Loading
    // the full image first was needlessly expensive for multi-megapixel photos
    // and made reopening a large gallery feel much slower than the grid needed.
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (source) {
        NSDictionary *options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1.0, ceil(side))),
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(source, 0,
                                                                     (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (imageRef) {
            UIImage *thumbnail = [UIImage imageWithCGImage:imageRef
                                                       scale:UIScreen.mainScreen.scale
                                                 orientation:UIImageOrientationUp];
            CGImageRelease(imageRef);
            return thumbnail;
        }
    }

    // Keep a compatibility fallback for a format ImageIO cannot thumbnail.
    UIImage *full = [UIImage imageWithContentsOfFile:path];
    if (!full) return nil;
    CGSize  sz     = CGSizeMake(side, side);
    UIGraphicsBeginImageContextWithOptions(sz, YES, 0);
    CGFloat scale  = MAX(sz.width / full.size.width, sz.height / full.size.height);
    CGFloat w      = full.size.width  * scale;
    CGFloat h      = full.size.height * scale;
    [full drawInRect:CGRectMake((sz.width - w) / 2, (sz.height - h) / 2, w, h)];
    UIImage *thumb = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return thumb;
}

- (void)dismissGalleryVideoPreview:(id)sender {
    [self.videoPlayerViewController.player pause];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)shareGalleryVideo:(UIBarButtonItem *)sender {
    if (!self.previewedVideoPath.length) return;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireVideoExportGateWithPresenter:self
                                    proceed:^{ [weakSelf shareGalleryVideoNow:sender]; }];
}

- (void)shareGalleryVideoNow:(UIBarButtonItem *)sender {
    if (!self.previewedVideoPath.length) return;
    [self.videoPlayerViewController.player pause];
    UIActivityViewController *activity = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:self.previewedVideoPath]]
        applicationActivities:nil];
    activity.popoverPresentationController.barButtonItem = sender;
    UIViewController *host = self.presentedViewController ?: self;
    [host presentViewController:activity animated:YES completion:nil];
}

- (BOOL)beginGalleryMediaWorkWithTitle:(NSString *)title {
    if (self.mediaWorkInFlight) return NO;
    self.mediaWorkInFlight = YES;
    self.mediaProgressOverlay = EZShowGalleryMediaProgress(self, title);
    return YES;
}

- (void)endGalleryMediaWork {
    self.mediaWorkInFlight = NO;
    [self.mediaProgressOverlay removeFromSuperview];
    self.mediaProgressOverlay = nil;
}

- (void)saveGalleryVideo:(UIBarButtonItem *)sender {
    if (!self.previewedVideoPath.length) return;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireVideoExportGateWithPresenter:self
                                    proceed:^{ [weakSelf saveGalleryVideoNow:sender]; }];
}

- (void)saveGalleryVideoNow:(UIBarButtonItem *)sender {
    if (!self.previewedVideoPath.length) return;
    if (![self beginGalleryMediaWorkWithTitle:
            NSLocalizedString(@"EZMedia.SaveToGalleryAndPhotos", nil)]) return;
    sender.enabled = NO;
    __weak typeof(self) weakSelf = self;
    [EZFileConvertTools saveVideoToGalleryAndPhotosAtURL:
        [NSURL fileURLWithPath:self.previewedVideoPath]
                                              completion:^(NSString *galleryPath, NSError *error) {
        sender.enabled = YES;
        [weakSelf endGalleryMediaWork];
        [weakSelf loadFilePaths];
        NSString *title = nil;
        NSString *message = nil;
        EZGallerySaveResultText(galleryPath, error, &title, &message);
        EZPresentGalleryMediaMessage(weakSelf, title, message);
    }];
}

- (void)addSoundToGalleryVideo:(id)sender {
    if (!self.previewedVideoPath.length || self.mediaWorkInFlight) return;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireVideoExportGateWithPresenter:self
                                    proceed:^{ [weakSelf addSoundToGalleryVideoNow:sender]; }];
}

- (void)addSoundToGalleryVideoNow:(id)sender {
    if (!self.previewedVideoPath.length || self.mediaWorkInFlight) return;
    NSString *videoPath = self.previewedVideoPath;
    [self.videoPlayerViewController.player pause];
    __weak typeof(self) weakSelf = self;
    EZGallerySoundPickerViewController *picker = [EZGallerySoundPickerViewController new];
    picker.onPickSound = ^(NSURL *soundURL) {
        if (![weakSelf beginGalleryMediaWorkWithTitle:
                NSLocalizedString(@"EZMedia.AddSound", nil)]) return;
        [EZFileConvertTools addSoundAtURL:soundURL
                               toVideoAtURL:[NSURL fileURLWithPath:videoPath]
                                 completion:^(NSURL *outputURL, NSError *error) {
            if (!outputURL) {
                [weakSelf endGalleryMediaWork];
                EZPresentGalleryMediaMessage(weakSelf,
                    NSLocalizedString(@"EZMedia.CouldNotAddSound", nil),
                    error.localizedDescription
                        ?: NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil));
                return;
            }
            [EZFileConvertTools saveVideoToGalleryAndPhotosAtURL:outputURL
                                                      completion:^(NSString *galleryPath, NSError *saveError) {
                if (![galleryPath isEqualToString:outputURL.path]) {
                    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                }
                [weakSelf endGalleryMediaWork];
                [weakSelf loadFilePaths];
                NSString *title = nil;
                NSString *message = nil;
                EZGallerySaveResultText(galleryPath, saveError, &title, &message);
                EZPresentGalleryMediaMessage(weakSelf, title, message);
            }];
        }];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    UIViewController *host = EZGalleryTopmostViewController(self);
    [host presentViewController:nav animated:YES completion:nil];
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.showingFolderList) {
        [cv deselectItemAtIndexPath:indexPath animated:NO];
        EZGalleryFolder folder = (EZGalleryFolder)[self folderIDs][(NSUInteger)indexPath.item].integerValue;
        [self openFolder:folder];
        return;
    }
    if (self.selectingPhotos) {
        [self updateSelectionControls];
        return;
    }
    NSString *path  = self.filePaths[indexPath.item];
    if (self.onSelectMediaURL) {
        self.onSelectMediaURL([NSURL fileURLWithPath:path]);
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    if ([@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString]) {
    // This player has its own AVPlayer, outside the shared player: if the
    // shared session is still in a mixable category from another feature,
    // the player's volume slider is dead — system volume UI needs a
    // non-mixable Playback session. Claim it before presenting.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    // One thing plays at a time: a song left playing in the shared
    // player would otherwise run underneath the video (for a music
    // video, the same audio twice, out of sync).
    [[EZMediaPlayerManager sharedManager] pause];
        AVPlayerViewController *player = [AVPlayerViewController new];
        player.player = [AVPlayer playerWithURL:[NSURL fileURLWithPath:path]];
        self.videoPlayerViewController = player;
        self.previewedVideoPath = path;
        player.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self
                                                          action:@selector(dismissGalleryVideoPreview:)];
        UIBarButtonItem *shareItem =
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(shareGalleryVideo:)];
        shareItem.accessibilityLabel = NSLocalizedString(@"EZGallery.Export.ShareClean", nil);
        UIBarButtonItem *saveItem =
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"arrow.down.to.line"]
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(saveGalleryVideo:)];
        saveItem.accessibilityLabel = NSLocalizedString(@"EZMedia.SaveToGalleryAndPhotos", nil);
        UIBarButtonItem *soundItem =
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(addSoundToGalleryVideo:)];
        soundItem.accessibilityLabel = NSLocalizedString(@"EZMedia.AddSound", nil);
        player.navigationItem.rightBarButtonItems = @[shareItem, saveItem, soundItem];
        UINavigationController *nav =
            [[UINavigationController alloc] initWithRootViewController:player];
        [self presentViewController:nav animated:YES completion:^{ [player.player play]; }];
        return;
    }
    UIImage  *image = EZImageFromFilePath(path);
    if (!image) return;

    if (self.onSelectImage) {
        self.onSelectImage(image);
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }

    EZPhotoDetailViewController *detail = [EZPhotoDetailViewController new];
    detail.image    = image;
    detail.filePath = path;
    detail.imagePrompt = EZGalleryPromptForPath(path);
    detail.galleryFilePaths = [self.filePaths copy];
    detail.galleryIndex = indexPath.item;

    __weak typeof(self) weakSelf = self;
    detail.onDeleted = ^{
        [weakSelf loadFilePaths];
    };

    [self.navigationController pushViewController:detail animated:YES];
}

- (BOOL)collectionView:(UICollectionView *)collectionView
shouldSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.showingFolderList) return YES;
    if (!self.chatAttachmentSelectionMode) return YES;
    NSUInteger limit = self.chatAttachmentSelectionLimit ?: 15;
    if (collectionView.indexPathsForSelectedItems.count < limit) return YES;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZGallery.AttachmentLimit", nil)
        message:[NSString stringWithFormat:NSLocalizedString(@"EZGallery.YouCanAttachUpToLu", nil),
                 (unsigned long)limit]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
    return NO;
}

- (void)collectionView:(UICollectionView *)collectionView didDeselectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectingPhotos) [self updateSelectionControls];
}

- (void)selectTapped {
    if (self.showingFolderList) return;
    self.selectingPhotos = !self.selectingPhotos;
    if (!self.selectingPhotos) [self.collectionView selectItemAtIndexPath:nil animated:NO scrollPosition:UICollectionViewScrollPositionNone];
    [self updateSelectionControls];
}

- (void)setupSelectionTrashButton {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:0.94];
    button.layer.cornerRadius = 28.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.45].CGColor;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = 0.35;
    button.layer.shadowRadius = 8.0;
    button.layer.shadowOffset = CGSizeMake(0, 3);
    button.tintColor = [UIColor systemRedColor];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    [button setImage:[UIImage systemImageNamed:@"trash" withConfiguration:cfg] forState:UIControlStateNormal];
    button.accessibilityLabel = NSLocalizedString(@"EZGallery.Delete", nil);
    [button addTarget:self action:@selector(deleteSelectedTapped) forControlEvents:UIControlEventTouchUpInside];
    button.hidden = YES;
    [self.view addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:56],
        [button.heightAnchor constraintEqualToConstant:56],
        [button.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [button.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
    ]];
    self.selectionTrashButton = button;
}

- (void)updateSelectionControls {
    self.selectionTrashButton.hidden = YES;
    if (self.musicVideoPickMode) {
        self.selectingPhotos = YES;
        NSUInteger pickCount = self.selectedPhotoPaths.count;
        self.selectButton = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZGallery.Cancel", nil) style:UIBarButtonItemStylePlain
            target:self action:@selector(closeTapped)];
        self.selectionMenuButton = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZGallery.MakeVideo", nil) style:UIBarButtonItemStyleDone
            target:self action:@selector(makeMusicVideoTapped)];
        self.selectionMenuButton.enabled = pickCount > 0;
        self.countLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZGallery.SelectedCount", nil),
                                (unsigned long)pickCount];
        self.navigationItem.rightBarButtonItems = @[self.selectionMenuButton, self.selectButton];
        return;
    }

    if (self.chatAttachmentSelectionMode) {
        self.selectingPhotos = YES;
        NSUInteger selectedCount = self.selectedAskAIPaths.count;
        self.selectButton = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZGallery.Cancel", nil) style:UIBarButtonItemStylePlain
            target:self action:@selector(closeTapped)];
        self.selectionMenuButton = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZGallery.Attach", nil) style:UIBarButtonItemStyleDone
            target:self action:@selector(attachSelectedToChatTapped)];
        self.selectionMenuButton.enabled = selectedCount > 0;
        self.countLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZGallery.SelectedCount", nil),
                                (unsigned long)selectedCount];
        self.navigationItem.rightBarButtonItems = @[self.selectionMenuButton, self.selectButton];
        return;
    }

    if (!self.selectingPhotos) {
        [self.collectionView.indexPathsForSelectedItems enumerateObjectsUsingBlock:^(NSIndexPath *path, NSUInteger idx, BOOL *stop) {
            [self.collectionView deselectItemAtIndexPath:path animated:NO];
        }];
        self.selectButton.title = NSLocalizedString(@"EZGallery.Select", nil);
        self.selectButton.enabled = !self.showingFolderList;
        UIBarButtonItem *countItem = [[UIBarButtonItem alloc] initWithCustomView:self.countLabel];
        self.navigationItem.rightBarButtonItems = @[self.selectButton, countItem];
        return;
    }
    NSUInteger count = self.collectionView.indexPathsForSelectedItems.count;
    self.selectionTrashButton.hidden = NO;
    self.selectionTrashButton.enabled = count > 0;
    self.selectionTrashButton.alpha = count > 0 ? 1.0 : 0.45;
    self.selectButton.title = NSLocalizedString(@"EZGallery.Done", nil);
    self.selectButton.enabled = YES;
    self.selectionMenuButton = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(presentSelectionActionSheet)];
    self.countLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZGallery.SelectedCount", nil), (unsigned long)count];
    self.navigationItem.rightBarButtonItems = @[self.selectionMenuButton, self.selectButton];
}

- (UIButton *)selectionActionButtonWithTitle:(NSString *)title
                                        image:(NSString *)imageName
                                        color:(UIColor *)color
                                    destructive:(BOOL)destructive
                                      enabled:(BOOL)enabled
                                      handler:(void (^)(void))handler {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.backgroundColor = destructive
        ? [UIColor colorWithRed:0.55 green:0.10 blue:0.18 alpha:0.34]
        : [UIColor colorWithWhite:1.0 alpha:0.07];
    button.layer.cornerRadius = 14.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = [color colorWithAlphaComponent:destructive ? 0.52 : 0.30].CGColor;
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
    button.tintColor = color;
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:color forState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:imageName] forState:UIControlStateNormal];
    button.imageView.contentMode = UIViewContentModeScaleAspectFit;
    button.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 0);
    button.enabled = enabled;
    button.alpha = enabled ? 1.0 : 0.38;
    if (handler) {
        [button addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            handler();
        }] forControlEvents:UIControlEventTouchUpInside];
    }
    return button;
}

- (void)dismissSelectionActionSheetWithCompletion:(void (^ _Nullable)(void))completion {
    UIView *overlay = self.selectionActionOverlay;
    if (!overlay) {
        if (completion) completion();
        return;
    }
    self.selectionActionOverlay = nil;
    [UIView animateWithDuration:0.16 animations:^{
        overlay.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        [overlay removeFromSuperview];
        if (completion) completion();
    }];
}

- (void)presentSelectionActionSheet {
    if (self.selectionActionOverlay) return;

    NSUInteger selectedCount = self.collectionView.indexPathsForSelectedItems.count;
    BOOL hasSelection = selectedCount > 0;
    BOOL hasAskableMedia = self.selectedAskAIPaths.count > 0;

    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    overlay.alpha = 0.0;
    self.selectionActionOverlay = overlay;
    [self.view addSubview:overlay];

    UIControl *dismissTarget = [[UIControl alloc] initWithFrame:overlay.bounds];
    dismissTarget.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [dismissTarget addTarget:self action:@selector(dismissSelectionActionSheet)
             forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:dismissTarget];

    CGFloat cardWidth = MIN(360.0, CGRectGetWidth(overlay.bounds) - 32.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardWidth, 390.0)];
    card.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds));
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [[EZTheme goldColor] colorWithAlphaComponent:0.35].CGColor;
    [overlay addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 22, cardWidth - 40, 26)];
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.5;
    title.text = NSLocalizedString(@"EZGallery.SelectedMedia", nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    title.textColor = [EZTheme goldColor];
    [card addSubview:title];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(24, 49, cardWidth - 48, 22)];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = 0.5;
    subtitle.text = selectedCount == 1
        ? @"1 item selected"
        : [NSString stringWithFormat:@"%lu items selected", (unsigned long)selectedCount];
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    subtitle.textColor = [EZTheme secondaryTextColor];
    [card addSubview:subtitle];

    __weak typeof(self) weakSelf = self;
    NSArray<NSDictionary<NSString *, id> *> *actions = @[
        @{ @"title": @"Ask AI a Question", @"image": @"questionmark.bubble.fill",
           @"color": [EZTheme goldColor],
           @"enabled": @(hasAskableMedia), @"destructive": @NO,
           @"handler": ^{ [weakSelf dismissSelectionActionSheetWithCompletion:^{ [weakSelf askAIAboutSelectedTapped]; }]; } },
        @{ @"title": @"Share", @"image": @"square.and.arrow.up",
           @"color": [EZTheme goldColor],
           @"enabled": @(hasSelection), @"destructive": @NO,
           @"handler": ^{ [weakSelf dismissSelectionActionSheetWithCompletion:^{ [weakSelf shareSelectedTapped]; }]; } },
        @{ @"title": @"Make Music Video", @"image": @"film.stack.fill",
           @"color": [EZTheme goldColor],
           @"enabled": @(hasSelection), @"destructive": @NO,
           @"handler": ^{ [weakSelf dismissSelectionActionSheetWithCompletion:^{ [weakSelf makeMusicVideoTapped]; }]; } },
        @{ @"title": NSLocalizedString(@"EZGallery.Delete", nil), @"image": @"trash.fill",
           @"color": [UIColor colorWithRed:1.0 green:0.38 blue:0.42 alpha:1.0],
           @"enabled": @(hasSelection), @"destructive": @YES,
           @"handler": ^{ [weakSelf dismissSelectionActionSheetWithCompletion:^{ [weakSelf deleteSelectedTapped]; }]; } },
    ];

    CGFloat rowY = 88.0;
    for (NSDictionary<NSString *, id> *action in actions) {
        void (^handler)(void) = action[@"handler"];
        UIButton *button = [self selectionActionButtonWithTitle:action[@"title"]
                                                           image:action[@"image"]
                                                           color:action[@"color"]
                                                     destructive:[action[@"destructive"] boolValue]
                                                         enabled:[action[@"enabled"] boolValue]
                                                         handler:handler];
        button.frame = CGRectMake(20, rowY, cardWidth - 40, 48);
        [card addSubview:button];
        rowY += 56.0;
    }

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(20, 325, cardWidth - 40, 44);
    [cancel setBackgroundImage:[EZTheme primaryGradientImage] forState:UIControlStateNormal];
    cancel.layer.cornerRadius = 13.0;
    cancel.clipsToBounds = YES;
    cancel.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    cancel.tintColor = [EZTheme userBubbleTextColor];
    [cancel setTitleColor:[EZTheme userBubbleTextColor] forState:UIControlStateNormal];
    [cancel setTitle:NSLocalizedString(@"EZGallery.Cancel", nil) forState:UIControlStateNormal];
    [cancel addTarget:self action:@selector(dismissSelectionActionSheet)
      forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    [UIView animateWithDuration:0.18 animations:^{
        overlay.alpha = 1.0;
    }];
}

- (void)dismissSelectionActionSheet {
    [self dismissSelectionActionSheetWithCompletion:nil];
}

- (NSArray<NSString *> *)selectedPhotoPaths {
    NSArray<NSIndexPath *> *selected = [self.collectionView.indexPathsForSelectedItems sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:selected.count];
    for (NSIndexPath *indexPath in selected) {
        if ((NSUInteger)indexPath.item < self.filePaths.count) [paths addObject:self.filePaths[(NSUInteger)indexPath.item]];
    }
    return paths;
}

// Ask AI accepts images and videos: images ride the vision path and a
// video is read by GPT-6.3 Astra in chat, so a video selection must not
// grey the action out. Keep the selected order so the attachment bubbles
// and the model see the same order as the gallery.
- (NSArray<NSString *> *)selectedAskAIPaths {
    static NSSet<NSString *> *askableExtensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        askableExtensions = [NSSet setWithArray:@[
            @"jpg", @"jpeg", @"png", @"heic", @"gif", @"webp", @"tiff", @"bmp",
            @"mp4", @"mov", @"m4v"
        ]];
    });

    NSMutableArray<NSString *> *askablePaths = [NSMutableArray array];
    for (NSString *path in [self selectedPhotoPaths]) {
        if ([askableExtensions containsObject:path.pathExtension.lowercaseString]) {
            [askablePaths addObject:path];
        }
    }
    return askablePaths;
}

- (void)askAIAboutSelectedTapped {
    NSArray<NSString *> *paths = [self selectedAskAIPaths];
    if (!paths.count) return;

    [[NSNotificationCenter defaultCenter]
        postNotificationName:EZAttachImageToChat
                      object:nil
                    userInfo:@{ @"filePaths": paths }];

    // Return directly to the composer. The notification is handled
    // synchronously, so every selected item is attached before the gallery
    // sheet goes away.
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)attachSelectedToChatTapped {
    if (self.selectedAskAIPaths.count == 0) return;
    [self askAIAboutSelectedTapped];
}

- (void)shareSelectedTapped {
    NSArray<NSString *> *paths = [self selectedPhotoPaths];
    if (!paths.count) return;
    // One video in the selection makes the whole share a video export.
    for (NSString *path in paths) {
        if ([EZEntitlementManager isVideoFileURL:[NSURL fileURLWithPath:path]]) {
            __weak typeof(self) weakSelf = self;
            [[EZEntitlementManager shared]
                requireVideoExportGateWithPresenter:self
                                            proceed:^{ [weakSelf shareSelectedNow]; }];
            return;
        }
    }
    [self shareSelectedNow];
}

- (void)shareSelectedNow {
    NSArray<NSString *> *paths = [self selectedPhotoPaths];
    if (!paths.count) return;
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *path in paths) {
        id item = EZShareItemForFilePath(path);
        if (item) [items addObject:item];
    }
    if (!items.count) return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = self.selectionMenuButton;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)startMusicRenderingOverlay {
    if (self.musicRenderingOverlay) return;
    EZKeepDeviceAwakeBegin(@"Music video rendering");
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithRed:0.03 green:0.10 blue:0.18 alpha:0.18];
    overlay.clipsToBounds = YES;
    self.musicRenderingOverlay = overlay;
    [self.view addSubview:overlay];

    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    self.musicRenderingBlur = [[UIVisualEffectView alloc] initWithEffect:effect];
    self.musicRenderingBlur.frame = overlay.bounds;
    self.musicRenderingBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.musicRenderingBlur.alpha = 0;
    [overlay addSubview:self.musicRenderingBlur];

    self.musicRenderingSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.musicRenderingSpinner.color = [UIColor colorWithRed:0.05 green:0.92 blue:0.72 alpha:1.0];
    self.musicRenderingSpinner.transform = CGAffineTransformMakeScale(1.7, 1.7);
    self.musicRenderingSpinner.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds) - 24);
    self.musicRenderingSpinner.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [overlay addSubview:self.musicRenderingSpinner];
    [self.musicRenderingSpinner startAnimating];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(28, CGRectGetMidY(overlay.bounds) + 20, overlay.bounds.size.width - 56, 54)];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.5;
    label.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleWidth;
    label.text = NSLocalizedString(@"EZGallery.MakingMusicVideoNloopingVisualsSyncing", nil);
    label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]; label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter; label.numberOfLines = 2;
    [overlay addSubview:label];

    self.musicWaveLayer = [CAGradientLayer layer];
    self.musicWaveLayer.frame = CGRectInset(overlay.bounds, -overlay.bounds.size.width, 0);
    self.musicWaveLayer.startPoint = CGPointMake(0, .5); self.musicWaveLayer.endPoint = CGPointMake(1, .5);
    self.musicWaveLayer.colors = @[(id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithRed:0 green:.95 blue:.74 alpha:.07].CGColor,
        (id)[UIColor colorWithRed:.20 green:.45 blue:1 alpha:.34].CGColor,
        (id)[UIColor colorWithRed:0 green:.95 blue:.74 alpha:.07].CGColor, (id)UIColor.clearColor.CGColor];
    self.musicWaveLayer.locations = @[@0, @.30, @.50, @.70, @1];
    self.musicWaveLayer.compositingFilter = @"screenBlendMode";
    [overlay.layer addSublayer:self.musicWaveLayer];
    CABasicAnimation *wave = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    wave.fromValue = @(-overlay.bounds.size.width); wave.toValue = @(overlay.bounds.size.width);
    wave.duration = 1.65; wave.repeatCount = HUGE_VALF;
    wave.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.musicWaveLayer addAnimation:wave forKey:@"ez.music.wave"];
    [UIView animateWithDuration:.45 animations:^{ self.musicRenderingBlur.alpha = .90; }];
}

- (void)stopMusicRenderingOverlay {
    UIView *overlay = self.musicRenderingOverlay;
    if (!overlay) return;
    [UIView animateWithDuration:.25 animations:^{ overlay.alpha = 0; } completion:^(__unused BOOL done) { [overlay removeFromSuperview]; }];
    self.musicRenderingOverlay = nil; self.musicRenderingBlur = nil; self.musicRenderingSpinner = nil; self.musicWaveLayer = nil;
    EZKeepDeviceAwakeEnd();
}

// A deliberately quick first-pass editor: selected visual clips are sequenced
// (and repeated as needed), their source audio is never copied, and the chosen
// music track defines the final duration exactly.
- (void)makeMusicVideoTapped {
    NSArray<NSString *> *paths = [self selectedPhotoPaths];
    if (!paths.count) return;
    self.musicVideoSourcePaths = paths;
    self.musicVideoRemoveWatermark = NO;
    self.musicVideoLyricSync = [[NSUserDefaults standardUserDefaults] objectForKey:@"EZMusicVideoLyricSync"]
        ? [[NSUserDefaults standardUserDefaults] boolForKey:@"EZMusicVideoLyricSync"] : YES;
    [self presentMusicAudioPrompt];
}

- (void)dismissMusicAudioPromptWithCompletion:(void (^ _Nullable)(void))completion {
    UIView *overlay = self.musicAudioPromptOverlay;
    if (!overlay) {
        if (completion) completion();
        return;
    }
    self.musicAudioPromptOverlay = nil;
    [UIView animateWithDuration:0.16 animations:^{
        overlay.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        [overlay removeFromSuperview];
        if (completion) completion();
    }];
}

- (void)dismissMusicAudioPrompt {
    [self dismissMusicAudioPromptWithCompletion:nil];
}

- (void)cancelMusicAudioPrompt {
    [self dismissMusicAudioPromptWithCompletion:^{ self.musicVideoSourcePaths = nil; }];
}

- (void)presentMusicAudioPrompt {
    if (self.musicAudioPromptOverlay) return;

    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    overlay.alpha = 0.0;
    self.musicAudioPromptOverlay = overlay;
    [self.view addSubview:overlay];

    UIControl *dismissTarget = [[UIControl alloc] initWithFrame:overlay.bounds];
    dismissTarget.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [dismissTarget addTarget:self action:@selector(cancelMusicAudioPrompt)
             forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:dismissTarget];

    CGFloat cardWidth = MIN(360.0, CGRectGetWidth(overlay.bounds) - 32.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardWidth, 514.0)];
    card.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds));
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0.63 green:0.35 blue:1.0 alpha:0.72].CGColor;
    [overlay addSubview:card];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"music.note.list"]];
    icon.frame = CGRectMake((cardWidth - 34.0) / 2.0, 20.0, 34.0, 34.0);
    icon.tintColor = [UIColor colorWithRed:0.10 green:0.92 blue:0.76 alpha:1.0];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [card addSubview:icon];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 60, cardWidth - 40, 25)];
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.5;
    title.text = NSLocalizedString(@"EZGallery.MakeMusicVideo", nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.74 green:0.52 blue:1.0 alpha:1.0];
    [card addSubview:title];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(24, 89, cardWidth - 48, 54)];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = 0.5;
    subtitle.text = NSLocalizedString(@"EZGallery.AttachYourOwnTrackPickA", nil);
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.numberOfLines = 3;
    subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    subtitle.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
    [card addSubview:subtitle];

    UILabel *lyricLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 155, cardWidth - 90, 48)];
    lyricLabel.text = NSLocalizedString(@"EZGallery.SyncVisualsToLyrics", nil);
    lyricLabel.textColor = UIColor.whiteColor;
    lyricLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    lyricLabel.numberOfLines = 2;
    [card addSubview:lyricLabel];
    UISwitch *lyricSwitch = [[UISwitch alloc] init];
    lyricSwitch.on = self.musicVideoLyricSync;
    lyricSwitch.center = CGPointMake(cardWidth - 48, 179);
    [lyricSwitch addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
        self.musicVideoLyricSync = lyricSwitch.on;
        [[NSUserDefaults standardUserDefaults] setBool:lyricSwitch.on
            forKey:@"EZMusicVideoLyricSync"];
    }] forControlEvents:UIControlEventValueChanged];
    [card addSubview:lyricSwitch];

    UILabel *watermarkLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 207, cardWidth - 90, 48)];
    watermarkLabel.text = NSLocalizedString(@"EZWatermark.RemoveWatermark", nil);
    watermarkLabel.textColor = UIColor.whiteColor;
    watermarkLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    watermarkLabel.numberOfLines = 2;
    [card addSubview:watermarkLabel];
    UISwitch *watermarkSwitch = [[UISwitch alloc] init];
    watermarkSwitch.on = NO;
    watermarkSwitch.onTintColor = [EZTheme goldColor];
    watermarkSwitch.center = CGPointMake(cardWidth - 48, 231);
    __weak typeof(self) weakSelf = self;
    [watermarkSwitch addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
        if (!watermarkSwitch.on) {
            weakSelf.musicVideoRemoveWatermark = NO;
            return;
        }
        // Anyone may check the switch; non-subscribers only get the
        // paid-feature popup and the switch snaps back off.
        watermarkSwitch.on = NO;
        [[EZEntitlementManager shared]
            requireWatermarkRemovalGateWithPresenter:weakSelf
                                             proceed:^{
            weakSelf.musicVideoRemoveWatermark = YES;
            watermarkSwitch.on = YES;
        }];
    }] forControlEvents:UIControlEventValueChanged];
    [card addSubview:watermarkSwitch];

    UIButton *attach = [self selectionActionButtonWithTitle:NSLocalizedString(@"EZGallery.AttachAudio", nil)
                                                       image:@"music.note"
                                                       color:[UIColor colorWithRed:0.10 green:0.92 blue:0.76 alpha:1.0]
                                                 destructive:NO
                                                     enabled:YES
                                                     handler:^{
        [weakSelf dismissMusicAudioPromptWithCompletion:^{
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeAudio] asCopy:YES];
            picker.delegate = weakSelf;
            [weakSelf presentViewController:picker animated:YES completion:nil];
        }];
    }];
    attach.frame = CGRectMake(20, 267, cardWidth - 40, 48);
    [card addSubview:attach];

    UIButton *library = [self selectionActionButtonWithTitle:NSLocalizedString(@"EZGallery.AiMusicLibrary", nil)
                                                          image:@"music.note.list"
                                                          color:[UIColor colorWithRed:0.38 green:0.72 blue:1.0 alpha:1.0]
                                                    destructive:NO enabled:YES handler:^{
        [weakSelf dismissMusicAudioPromptWithCompletion:^{ [weakSelf presentSongLibraryPicker]; }];
    }];
    library.frame = CGRectMake(20, 323, cardWidth - 40, 48);
    [card addSubview:library];

    UIButton *generate = [self selectionActionButtonWithTitle:NSLocalizedString(@"EZGallery.GenerateSyncedMusic", nil)
                                                         image:@"sparkles"
                                                         color:[UIColor colorWithRed:0.74 green:0.52 blue:1.0 alpha:1.0]
                                                   destructive:NO enabled:YES handler:^{
        [weakSelf dismissMusicAudioPromptWithCompletion:^{ [weakSelf generateElevenMusicVideo]; }];
    }];
    generate.frame = CGRectMake(20, 379, cardWidth - 40, 48);
    [card addSubview:generate];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(20, 439, cardWidth - 40, 44);
    cancel.backgroundColor = [UIColor colorWithRed:0.63 green:0.35 blue:1.0 alpha:0.88];
    cancel.layer.cornerRadius = 13.0;
    cancel.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    cancel.tintColor = UIColor.whiteColor;
    [cancel setTitle:NSLocalizedString(@"EZGallery.Cancel", nil) forState:UIControlStateNormal];
    [cancel addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
        [weakSelf cancelMusicAudioPrompt];
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    [UIView animateWithDuration:0.18 animations:^{ overlay.alpha = 1.0; }];
}

- (void)presentSongLibraryPicker {
    EZMusicLibraryManager *manager = [EZMusicLibraryManager sharedManager];
    BOOL hasSongs = NO;
    for (NSString *entryID in [manager localSongEntryIDs]) {
        if ([manager localSongURLForEntryID:entryID]) { hasSongs = YES; break; }
    }
    if (!hasSongs) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZGallery.NoAiSongsYet", nil)
                                                                         message:NSLocalizedString(@"EZGallery.GenerateASongInAiMusic", nil)
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    EZGallerySongPickerViewController *picker = [EZGallerySongPickerViewController new];
    __weak typeof(self) weakSelf = self;
    picker.onPickSong = ^(NSURL *songURL) {
        [weakSelf renderMusicVideoWithAudioURL:songURL sources:weakSelf.musicVideoSourcePaths];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    [self presentViewController:nav animated:YES completion:nil];
}


- (void)generateElevenMusicVideo {
    if (!self.musicVideoSourcePaths.count) return;
    self.awaitingElevenVideoMusic = YES;
    // A silent first pass is the visual analysis input; the final pass below uses
    // ElevenLabs' returned audio and is the only one surfaced to the user.
    [self renderMusicVideoWithAudioURL:[EZMusicVideoRenderer silentWAVURLForSeconds:60] sources:self.musicVideoSourcePaths];
}

- (void)finishMusicVideoWithErrorMessage:(NSString *)message cleanupURLs:(NSArray<NSURL *> *)urls {
    for (NSURL *url in urls) {
        if (url) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self stopMusicRenderingOverlay];
        self.musicVideoSourcePaths = nil;
        UIAlertController *failure = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZGallery.CouldnTMakeVideo", nil)
                                                                          message:message ?: NSLocalizedString(@"EZGallery.PleaseTryADifferentAudioFile", nil)
                                                                   preferredStyle:UIAlertControllerStyleAlert];
        [failure addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:failure animated:YES completion:nil];
    });
}

- (void)finishMusicVideoAtURL:(NSURL *)finalURL temporaryURL:(NSURL *)tempURL {
    if (tempURL) [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.awaitingElevenVideoMusic) {
            self.awaitingElevenVideoMusic = NO;
            NSArray<NSString *> *sources = self.musicVideoSourcePaths;
            [[EZMusicService sharedService] generateMusicForVideoURLs:@[finalURL] description:nil completion:^(NSData *audioData, NSError *error) {
                [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                if (!audioData.length) { [self finishMusicVideoWithErrorMessage:error.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldnTGenerateMusicForThat", nil) cleanupURLs:@[]]; return; }
                NSURL *audioURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"eleven-video-music-%@.mp3", NSUUID.UUID.UUIDString]]];
                [audioData writeToURL:audioURL atomically:YES];
                [self renderMusicVideoWithAudioURL:audioURL sources:sources];
            }];
            return;
        }
        [self stopMusicRenderingOverlay];
        // Index the finished video like a chat music video: video first
        // so Memories thumbnails it, sources behind it for filename
        // search. Gallery edits already save their one memory this way.
        {
            NSArray<NSString *> *sources = self.musicVideoSourcePaths ?: @[];
            NSString *token = [EZAuthManager shared].accessToken;
            if (token.length && finalURL.path.length) {
                NSMutableArray<NSString *> *attachments =
                    [NSMutableArray arrayWithObject:finalURL.path];
                for (NSString *source in sources) {
                    if (source.length && ![attachments containsObject:source]) {
                        [attachments addObject:source];
                    }
                }
                NSString *prompt = [NSString stringWithFormat:
                    @"Make a music video from %lu gallery item(s).",
                    (unsigned long)sources.count];
                NSString *answer = [NSString stringWithFormat:
                    @"Created a music video in the gallery and saved it as %@.",
                    finalURL.path.lastPathComponent ?: @"music-video.mp4"];
                createMemoryFromCompletion(prompt, answer, token, nil, attachments,
                ^(NSString *entry) {
                    if (entry) EZLog(EZLogLevelInfo, @"MEMORY",
                                     @"Saved gallery music-video memory");
                });
            }
        }
        self.musicVideoSourcePaths = nil;
        [self loadFilePaths];
        // The finished video is saved in the gallery either way;
        // sharing it out is the export the paywall gates.
        __weak typeof(self) weakSelf = self;
        [[EZEntitlementManager shared]
            requireVideoExportGateWithPresenter:self
                                        proceed:^{
            UIActivityViewController *share = [[UIActivityViewController alloc]
                initWithActivityItems:@[finalURL] applicationActivities:nil];
            [weakSelf presentViewController:share animated:YES completion:nil];
        }];
    });
}


- (void)renderMusicVideoWithAudioURL:(NSURL *)audioURL sources:(NSArray<NSString *> *)paths {
    if (!audioURL || !paths.count) return;
    [self startMusicRenderingOverlay];
    __weak typeof(self) weakSelf = self;
    if (self.musicVideoLyricSync && !self.awaitingElevenVideoMusic) {
        [EZLyricMusicVideoPlanner planTimelineForAudioURL:audioURL
                                           preferredPaths:paths
                                                   lyrics:nil
                                               completion:^(NSArray<NSDictionary *> *timeline) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!timeline.count) {
                strongSelf.musicVideoLyricSync = NO;
                [strongSelf renderMusicVideoWithAudioURL:audioURL sources:paths];
                return;
            }
            [EZMusicVideoRenderer renderWithTimeline:timeline audioURL:audioURL
                transition:EZMusicVideoTransitionAuto maxDurationSeconds:0
                outputDirectory:[strongSelf attachmentsPath]
                title:nil artist:nil
                watermarkEnabled:!(strongSelf.musicVideoRemoveWatermark &&
                    [EZEntitlementManager shared].canRemoveWatermark)
                completion:^(NSURL *finalURL, NSError *error) {
                    if (finalURL) {
                        [weakSelf finishMusicVideoAtURL:finalURL temporaryURL:nil];
                    } else {
                        [weakSelf finishMusicVideoWithErrorMessage:error.localizedDescription cleanupURLs:@[]];
                    }
                }];
        }];
        return;
    }
    [EZMusicVideoRenderer renderWithSourcePaths:paths
                                       audioURL:audioURL
                                     transition:EZMusicVideoTransitionAuto
                                secondsPerImage:0
                             maxDurationSeconds:0
                                outputDirectory:[self attachmentsPath]
                                     title:nil artist:nil
                                watermarkEnabled:!(self.musicVideoRemoveWatermark &&
                    [EZEntitlementManager shared].canRemoveWatermark)
                                     completion:^(NSURL *finalURL, NSError *error) {
        if (finalURL) {
            [weakSelf finishMusicVideoAtURL:finalURL temporaryURL:nil];
        } else {
            [weakSelf finishMusicVideoWithErrorMessage:error.localizedDescription cleanupURLs:@[]];
        }
    }];
}

- (void)deleteSelectedTapped {
    NSArray<NSString *> *paths = [self selectedPhotoPaths];
    if (!paths.count) return;
    [self presentDeleteConfirmationForPaths:paths];
}

// The delete confirmation in the gallery's own card style (dimmed
// overlay + dark card), not the stock system alert.
- (void)presentDeleteConfirmationForPaths:(NSArray<NSString *> *)paths {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    overlay.alpha = 0;
    [self.view addSubview:overlay];

    CGFloat cardWidth = MIN(350.0, self.view.bounds.size.width - 36.0);
    CGFloat cardHeight = 216.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardWidth, cardHeight)];
    card.center = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    card.backgroundColor = [UIColor colorWithRed:0.055 green:0.06 blue:0.13 alpha:1.0];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.5].CGColor;
    // Keep the card centered if the device rotates while it is up — the
    // sibling cards in this file already do this.
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [overlay addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 22, cardWidth - 40, 28)];
    title.text = NSLocalizedString(@"EZGallery.DeleteTitle", nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    [card addSubview:title];

    UILabel *message = [[UILabel alloc] initWithFrame:CGRectMake(24, 54, cardWidth - 48, 40)];
    message.text = paths.count == 1
        ? NSLocalizedStringWithDefaultValue(@"EZGallery.DeleteMessageOne", nil, [NSBundle mainBundle],
                                            @"Permanently delete 1 selected photo?", nil)
        : [NSString stringWithFormat:NSLocalizedString(@"EZGallery.DeleteMessage", nil), (unsigned long)paths.count];
    message.numberOfLines = 2;
    message.textAlignment = NSTextAlignmentCenter;
    message.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    message.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    [card addSubview:message];

    // `dismissThen` is retained by the button actions, which the card
    // retains — capturing the overlay/card strongly here closed a retain
    // cycle that leaked the whole card on every presentation. The guard
    // also stops a second tap inside the 0.2s fade from running the
    // action twice.
    __weak UIView *weakOverlay = overlay;
    __weak UIView *weakCard = card;
    __block BOOL cardDismissing = NO;
    void (^dismissThen)(void (^)(void)) = ^(void (^completion)(void)) {
        if (cardDismissing) return;
        cardDismissing = YES;
        UIView *strongOverlay = weakOverlay;
        UIView *strongCard = weakCard;
        if (!strongOverlay) { if (completion) completion(); return; }
        [UIView animateWithDuration:0.20 animations:^{
            strongOverlay.alpha = 0;
            strongCard.transform = CGAffineTransformMakeScale(0.90, 0.90);
        } completion:^(BOOL finished) {
            [strongOverlay removeFromSuperview];
            if (completion) completion();
        }];
    };

    __weak typeof(self) weakSelf = self;
    UIButton *deleteButton = [UIButton buttonWithType:UIButtonTypeSystem];
    deleteButton.frame = CGRectMake(20, 108, cardWidth - 40, 50);
    deleteButton.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.16];
    deleteButton.layer.cornerRadius = 13.0;
    deleteButton.layer.borderWidth = 1.0;
    deleteButton.layer.borderColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.45].CGColor;
    [deleteButton setTitle:NSLocalizedString(@"EZGallery.Delete", nil) forState:UIControlStateNormal];
    [deleteButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    deleteButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [deleteButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        dismissThen(^{
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSString *path in paths) [fm removeItemAtPath:path error:nil];
            [weakSelf.thumbnailCache removeAllObjects];
            weakSelf.selectingPhotos = NO;
            [weakSelf loadFilePaths];
            [weakSelf updateSelectionControls];
        });
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:deleteButton];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(40, cardHeight - 48, cardWidth - 80, 34);
    [cancel setTitle:NSLocalizedString(@"EZGallery.Cancel", nil) forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:0.75 alpha:1.0] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [cancel addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) { dismissThen(nil); }]
      forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    // Tap outside the card cancels, like the restore card in ChatHistory.
    UITapGestureRecognizer *tapOut = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(deleteOverlayTapped:)];
    tapOut.cancelsTouchesInView = NO;
    [overlay addGestureRecognizer:tapOut];

    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.76 initialSpringVelocity:0.45
                        options:UIViewAnimationOptionCurveEaseOut animations:^{
        overlay.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

// The delete card is the overlay's only subview, so a tap that lands
// outside it is a tap on the dimmed background — dismiss with no action.
// Taps inside the card (including on the buttons) are ignored here.
- (void)deleteOverlayTapped:(UITapGestureRecognizer *)gesture {
    UIView *overlay = gesture.view;
    UIView *card = overlay.subviews.firstObject;
    if (!overlay || !card) return;
    if (CGRectContainsPoint(card.frame, [gesture locationInView:overlay])) return;
    [UIView animateWithDuration:0.20 animations:^{
        overlay.alpha = 0;
        card.transform = CGAffineTransformMakeScale(0.90, 0.90);
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
    }];
}

// ── Close ─────────────────────────────────────────────────────────────────────

- (void)addPhotosTapped {
    __weak typeof(self) weakSelf = self;
    EZPresentPhotoSourcePicker(self, ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
        configuration.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[[PHPickerFilter imagesFilter], [PHPickerFilter videosFilter]]];
        configuration.selectionLimit = 0; // Native Photos supports multi-select.
        PHPickerViewController *picker = [[PHPickerViewController alloc]
            initWithConfiguration:configuration];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }, ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeImage, UTTypeMovie, UTTypeGIF] asCopy:YES];
        picker.delegate = self;
        picker.allowsMultipleSelection = YES;
        [self presentViewController:picker animated:YES completion:nil];
    }, nil);
}

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    for (PHPickerResult *result in results) {
        NSItemProvider *provider = result.itemProvider;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
            [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:^(NSURL *url, NSError *error) {
                NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
                if (!data.length) return;
                dispatch_async(dispatch_get_main_queue(), ^{ if (EZPhotoGallerySaveWithOrigin(data, @"photo_video.mov", @"attached")) [self loadFilePaths]; });
            }];
            continue;
        }
        if ([provider hasItemConformingToTypeIdentifier:UTTypeGIF.identifier]) {
            [provider loadFileRepresentationForTypeIdentifier:UTTypeGIF.identifier completionHandler:^(NSURL *url, NSError *error) {
                NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
                if (!data.length) return;
                dispatch_async(dispatch_get_main_queue(), ^{ if (EZPhotoGallerySaveWithOrigin(data, @"photo_import.gif", @"attached")) [self loadFilePaths]; });
            }];
            continue;
        }
        if (![provider canLoadObjectOfClass:[UIImage class]]) continue;
        [provider loadObjectOfClass:[UIImage class]
                 completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
            UIImage *image = [object isKindOfClass:[UIImage class]] ? object : nil;
            NSData *data = image ? UIImagePNGRepresentation(image) : nil;
            if (!data.length) {
                EZLogf(EZLogLevelWarning, @"GALLERY", @"Could not import a selected Photos image: %@", error);
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (EZPhotoGallerySaveWithOrigin(data, @"photo_import.png", @"attached")) [self loadFilePaths];
            });
        }];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (self.musicVideoSourcePaths.count) {
        NSURL *audioURL = urls.firstObject;
        if (audioURL) [self renderMusicVideoWithAudioURL:audioURL sources:self.musicVideoSourcePaths];
        else self.musicVideoSourcePaths = nil;
        return;
    }
    for (NSURL *url in urls) {
        BOOL accessed = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (accessed) [url stopAccessingSecurityScopedResource];
        if (!data.length) {
            EZLogf(EZLogLevelWarning, @"GALLERY", @"Could not import image from %@", url.lastPathComponent);
            continue;
        }
        NSString *filename = url.lastPathComponent.length ? url.lastPathComponent : @"cloud_photo";
        EZPhotoGallerySaveWithOrigin(data, filename, @"attached");
    }
    [self loadFilePaths];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
