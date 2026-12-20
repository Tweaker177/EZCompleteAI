//
//  EZAttachMenuViewController.m
//  EZCompleteUI
//

#import "EZAttachMenuViewController.h"

static NSArray<NSDictionary *> *EZAttachRows(void) {
    return @[
        @{ @"title": NSLocalizedString(@"EZAttachMenu.TranscribeAudioVideo", nil),   @"subtitle": NSLocalizedString(@"EZAttachMenu.WhisperTranscription", nil),         @"icon": @"waveform" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.AttachAudioFile", nil),        @"subtitle": NSLocalizedString(@"EZAttachMenu.AudioForMusicVideo", nil),          @"icon": @"music.note" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.AnalyzePdfEpubTextFile", nil),  @"subtitle": NSLocalizedString(@"EZAttachMenu.ExtractsAndSummarizesText", nil),   @"icon": @"doc.text" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.AttachImageFromFiles", nil),    @"subtitle": NSLocalizedString(@"EZAttachMenu.VisionAnalysisOrImageEdit", nil),  @"icon": @"photo.on.rectangle" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.ChooseFromPhotoLibrary", nil),  @"subtitle": NSLocalizedString(@"EZAttachMenu.PickAPhotoFromYourLibrary", nil), @"icon": @"photo.stack" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.AttachFromGallery", nil),        @"subtitle": NSLocalizedString(@"EZAttachMenu.SelectImagesAlreadyInEzGallery", nil), @"icon": @"square.grid.2x2" },
        @{ @"title": NSLocalizedString(@"EZAttachMenu.AskAboutAVideo", nil),          @"subtitle": NSLocalizedString(@"EZAttachMenu.Gpt63AstraWatchesIt", nil),          @"icon": @"play.rectangle" },
        @{ @"title": NSLocalizedString(@"EZGallery.MakeGIF", nil),                    @"subtitle": NSLocalizedString(@"EZAttachMenu.MakeGIFFromAttached", nil),        @"icon": @"photo.stack.fill" },
    ];
}

@implementation EZAttachMenuViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZAttachMenu.Attach", nil);
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(_dismiss)];
}

- (void)_dismiss {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return (NSInteger)EZAttachRows().count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"AttachCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AttachCell"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSDictionary *row = EZAttachRows()[(NSUInteger)ip.row];
    cell.textLabel.text            = row[@"title"];
    cell.textLabel.font            = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.detailTextLabel.text      = row[@"subtitle"];
    cell.detailTextLabel.font      = [UIFont systemFontOfSize:13];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.imageView.image           = [UIImage systemImageNamed:row[@"icon"]];
    cell.imageView.tintColor       = [UIColor systemBlueColor];
    BOOL isMakeGIFRow = ip.row == (NSInteger)EZAttachRows().count - 1;
    BOOL rowEnabled = !isMakeGIFRow || self.makeGIFEnabled;
    cell.selectionStyle = rowEnabled ? UITableViewCellSelectionStyleDefault
                                     : UITableViewCellSelectionStyleNone;
    cell.accessoryType = rowEnabled ? UITableViewCellAccessoryDisclosureIndicator
                                    : UITableViewCellAccessoryNone;
    cell.textLabel.textColor = rowEnabled ? [UIColor labelColor] : [UIColor tertiaryLabelColor];
    cell.detailTextLabel.textColor = rowEnabled ? [UIColor secondaryLabelColor]
                                                : [UIColor tertiaryLabelColor];
    cell.imageView.tintColor = rowEnabled ? [UIColor systemBlueColor]
                                          : [UIColor tertiaryLabelColor];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.row == (NSInteger)EZAttachRows().count - 1 && !self.makeGIFEnabled) return;
    [self dismissViewControllerAnimated:YES completion:^{
        switch (ip.row) {
            case 0: if (self.onWhisper)     self.onWhisper();     break;
            case 1: if (self.onAudio)       self.onAudio();       break;
            case 2: if (self.onAnalyze)     self.onAnalyze();     break;
            case 3: if (self.onImageFiles)  self.onImageFiles();  break;
            case 4: if (self.onPhotoLibrary) self.onPhotoLibrary(); break;
            case 5: if (self.onGallery)      self.onGallery();      break;
            case 6: if (self.onVideo)        self.onVideo();        break;
            case 7: if (self.onMakeGIF)      self.onMakeGIF();      break;
        }
    }];
}

@end
