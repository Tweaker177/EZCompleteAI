    // SettingsViewController.m
    // EZCompleteUI v1.4
    //
    // Changes from v1.3:
    //   - Replaced "Donate via PayPal" button and method with "Legal & Policies"
    //     button that opens EZPoliciesViewController (Terms / Privacy / Refund).
    //   - Added #import for EZPoliciesViewController.
    //   - donate method removed (app now has a coin store; donation button obsolete).

    #import "SettingsViewController.h"
    #import "MemoriesViewController.h"
    #import "EZMemorySummaryViewController.h"
    #import "TextToSpeechViewController.h"
    #import "ElevenLabsCloneViewController.h"
    #import "EZTTSVoiceService.h"
    #import "SupportRequestViewController.h"
    #import "LoginViewController.h"
    #import "EZCoinStoreViewController.h"
    #import "EZPoliciesViewController.h"
    #import "EZGitHubSettingsViewController.h"
    #import "EZGitHubService.h"
    #import "EZTheme.h"
    #import "EZAuthManager.h"
    #import "EZSupabaseConfig.h"
    #import "EZEntitlementManager.h"
    #import "EZReferralManager.h"
    #import "helpers.h"
    #import <SafariServices/SafariServices.h>
    #import <Vision/Vision.h>

    static NSString * const kHelperTemperatureDefaultsKey = @"helperTemperature";
    static NSString * const kEZReferralCardTemplateURL = @"https://ezcompleteai.wordpress.com/wp-content/uploads/2026/12/0b849baf-9e2e-4fca-897e-9a5880c305fb-photo-03a517c0-cfdf-4416-8f82-468f5c85ff46.jpg";
    static NSString * const kSpeedModeDefaultsKey       = @"fastMode";

    // Speed modes in segment order. Index 1 (@"standard") is the default and
    // sends no service tier; the others map to service_tier in ez-chat.
    static NSArray<NSString *> *EZSpeedModeValues(void) {
        return @[@"flex", @"standard", @"fast", @"ultrafast"];
    }

    // PayPal sandbox plan ID — replace with live Plan ID before release
    static NSString * const kPayPalPlanID = @"P-1HW38522AL709604TNHUUASA";


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Private interface
    // ─────────────────────────────────────────────────────────────────────────────

    @interface SettingsViewController () <UITextFieldDelegate, UITextViewDelegate,
                                          SFSafariViewControllerDelegate>

    // ── Scroll container ──────────────────────────────────────────────────────────
    @property (nonatomic, strong) UIScrollView *scrollView;

    // ── Subscription ──────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UILabel  *subscriptionStatusLabel;
    @property (nonatomic, strong) UILabel  *coinBalanceLabel;
    @property (nonatomic, strong) UILabel  *referralCodeLabel;
    @property (nonatomic, strong) UIImageView *referralCardView;
    @property (nonatomic, strong) UIImage     *referralTemplateImage;

    // ── System prompt ─────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UITextView   *systemMsgView;
    @property (nonatomic, assign) CGFloat       systemMsgViewHeight;

    // ── Sliders ───────────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UISlider     *tempSlider;
    @property (nonatomic, strong) UISlider     *helperTempSlider;
    @property (nonatomic, strong) UISlider     *freqSlider;
    @property (nonatomic, strong) UILabel      *tempLabel;
    @property (nonatomic, strong) UILabel      *helperTempLabel;
    @property (nonatomic, strong) UILabel      *freqLabel;

    // ── Speed mode ────────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UISegmentedControl *speedModeControl;

    // ── Web search ────────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UITextField  *webLocationField;
    @property (nonatomic, strong) UISwitch     *webSearchSwitch;

    // ── Helper direct answers ─────────────────────────────────────────────────────
    @property (nonatomic, strong) UISwitch     *helperDirectAnswersSwitch;
    @property (nonatomic, strong) UIButton     *githubButton;
#ifdef DEBUG
    @property (nonatomic, strong) UISwitch     *slotTestModeSwitch;
#endif

    // ── ElevenLabs TTS ────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UITextField  *elVoiceField;
    @property (nonatomic, strong) UISlider     *elStabilitySlider;
    @property (nonatomic, strong) UILabel      *elStabilityLabel;
    @property (nonatomic, strong) UISlider     *elStyleSlider;
    @property (nonatomic, strong) UILabel      *elStyleLabel;
    @property (nonatomic, strong) UISlider     *elSimilaritySlider;
    @property (nonatomic, strong) UILabel      *elSimilarityLabel;
    @property (nonatomic, strong) UISlider     *elSpeedSlider;
    @property (nonatomic, strong) UILabel      *elSpeedLabel;
    @property (nonatomic, strong) UISwitch     *elSpeakerBoostSwitch;

    // ── ElevenLabs Voice Cloning ──────────────────────────────────────────────────

/*
    // ── Sora video ────────────────────────────────────────────────────────────────
    @property (nonatomic, strong) UITextField  *soraModelField;
    @property (nonatomic, strong) UITextField  *soraSizeField;
    @property (nonatomic, strong) UISlider     *soraDurationSlider;
    @property (nonatomic, strong) UILabel      *soraDurationLabel;
**/
    @end


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Implementation
    // ─────────────────────────────────────────────────────────────────────────────

    @implementation SettingsViewController

    - (void)viewDidLoad {
        [super viewDidLoad];
        self.title = @"Settings";
        self.view.backgroundColor = [EZTheme chatBackgroundColor];
        self.navigationController.navigationBar.standardAppearance   = [EZTheme navigationBarAppearance];
        self.navigationController.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
        self.navigationController.navigationBar.tintColor            = [EZTheme goldColor];
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                 target:self
                                 action:@selector(saveAndClose)];

        [self setupUI];
        [self loadSettings];

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(keyboardShow:)
                   name:UIKeyboardWillShowNotification object:nil];
        [nc addObserver:self selector:@selector(keyboardHide:)
                   name:UIKeyboardWillHideNotification object:nil];
        [nc addObserver:self selector:@selector(keyboardShow:)
                   name:UIKeyboardWillChangeFrameNotification object:nil];
        [nc addObserver:self selector:@selector(refreshSubscriptionDisplay)
                   name:@"EZSubscriptionUpdated" object:nil];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(dismissKeyboard)];
        tap.cancelsTouchesInView = NO;
        [self.scrollView addGestureRecognizer:tap];

        EZLog(EZLogLevelInfo, @"SETTINGS", @"Settings opened");
    }

    - (void)viewWillAppear:(BOOL)animated {
        [super viewWillAppear:animated];
        [self refreshSubscriptionDisplay];
        [self refreshGitHubButton];
        [EZReferralManager applyPendingReferralCode];
        [self refreshReferralCodeLabel];
    }

    - (void)dealloc {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }

    - (void)dismissKeyboard {
        [self.view endEditing:YES];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Keyboard handling
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)keyboardShow:(NSNotification *)notification {
        CGRect keyboardFrame = [notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
        UIEdgeInsets insets  = UIEdgeInsetsMake(0, 0, keyboardFrame.size.height, 0);
        self.scrollView.contentInset          = insets;
        self.scrollView.scrollIndicatorInsets = insets;
    }

    - (void)keyboardHide:(NSNotification *)notification {
        self.scrollView.contentInset          = UIEdgeInsetsZero;
        self.scrollView.scrollIndicatorInsets = UIEdgeInsetsZero;
    }

    - (BOOL)textFieldShouldReturn:(UITextField *)textField {
        [textField resignFirstResponder];
        return YES;
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - API Key field masking
    // ─────────────────────────────────────────────────────────────────────────────


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - UI Setup
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)setupUI {
        self.scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
        self.scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:self.scrollView];

        CGFloat w = self.view.frame.size.width - 40;
        CGFloat y = 20;

        // ── App Version ──────────────────────────────────────────────────────────
        NSDictionary *infoPlist  = [NSBundle mainBundle].infoDictionary;
        NSString *appVersion     = infoPlist[@"CFBundleShortVersionString"] ?: @"?";
        NSString *buildNumber    = infoPlist[@"CFBundleVersion"]            ?: @"?";
        UILabel *versionLabel    = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 20)];
        versionLabel.adjustsFontSizeToFitWidth = YES;
        versionLabel.minimumScaleFactor = 0.5;
        versionLabel.text        = [NSString stringWithFormat:@"EZCompleteAI  v%@  (build %@)",
                                     appVersion, buildNumber];
        versionLabel.font        = [UIFont systemFontOfSize:12];
        versionLabel.textColor   = [EZTheme secondaryTextColor];
        versionLabel.textAlignment = NSTextAlignmentCenter;
        [self.scrollView addSubview:versionLabel];
        y += 30;

        // ── GitHub ────────────────────────────────────────────────────────────────
        [self addSection:@"🐙 GitHub" y:&y];
        [self addLabel:@"Let chat models read your repos (and, if you allow it, propose changes)." y:&y];
        self.githubButton = [self addButton:@"Connect GitHub"
                  color:[UIColor systemGrayColor]
                 action:@selector(openGitHubSettings)
                      y:&y w:w];

        // ── Subscription ─────────────────────────────────────────────────────────
        [self addSection:@"💎 Subscription" y:&y];

        self.subscriptionStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 33)];
        self.subscriptionStatusLabel.numberOfLines = 2;
        self.subscriptionStatusLabel.font = [UIFont systemFontOfSize:13];
        self.subscriptionStatusLabel.textColor = [EZTheme secondaryTextColor];
        self.subscriptionStatusLabel.text = @"Loading...";
        [self.scrollView addSubview:self.subscriptionStatusLabel];
        y += 39;

        self.coinBalanceLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 20)];
        self.coinBalanceLabel.adjustsFontSizeToFitWidth = YES;
        self.coinBalanceLabel.minimumScaleFactor = 0.5;
        self.coinBalanceLabel.font = [UIFont systemFontOfSize:13];
        self.coinBalanceLabel.textColor = [EZTheme secondaryTextColor];
        self.coinBalanceLabel.text = @"";
        [self.scrollView addSubview:self.coinBalanceLabel];
        y += 30;

        [self addButton:@"💎 Subscribe / Manage Subscription"
                  color:[UIColor systemBlueColor]
                 action:@selector(openSubscribePage)
                      y:&y w:w];

        [self addButton:@"🔄 Restore / Refresh Subscription"
                  color:[UIColor systemGreenColor]
                 action:@selector(refreshSubscription)
                      y:&y w:w];

        [self addButton:@"🚪 Sign Out"
                  color:[UIColor systemGrayColor]
                 action:@selector(signOut)
                      y:&y w:w];

        // ── Invite Friends ───────────────────────────────────────────────────────
        [self addSection:@"🎁 Invite Friends" y:&y];
        self.referralCodeLabel = [self addLabel:@"Your referral code: …" y:&y];
        [self addLabel:@"Friends who sign up with your code get 200 free coins — and so do you." y:&y];
        self.referralCardView = [[UIImageView alloc] initWithFrame:CGRectMake(20, y, w, w)];
        self.referralCardView.contentMode = UIViewContentModeScaleAspectFit;
        self.referralCardView.layer.cornerRadius = 12;
        self.referralCardView.clipsToBounds = YES;
        self.referralCardView.userInteractionEnabled = YES;
        [self.referralCardView addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(shareReferralCard)]];
        [self.scrollView addSubview:self.referralCardView];
        y += w + 4;
        [self addLabel:@"Tap the card to share it with your code on it." y:&y];
        [self loadReferralTemplate];
        [self addButton:@"📋 Copy My Referral Code"
                  color:[UIColor systemTealColor]
                 action:@selector(copyReferralCode)
                      y:&y w:w];
        [self addButton:@"📤 Share EZCompleteAI"
                  color:[UIColor systemIndigoColor]
                 action:@selector(shareReferralCard)
                      y:&y w:w];

        // ── OpenAI ───────────────────────────────────────────────────────────────
        // ── Model Preferences ─────────────────────────────────────────────────────
        [self addLabel:@"Model Preferences (Optional):" y:&y];

        CGFloat minTextViewHeight = 80.0;
        self.systemMsgView = [[UITextView alloc] initWithFrame:CGRectMake(20, y, w, minTextViewHeight)];
        self.systemMsgView.font          = [UIFont systemFontOfSize:14];
        self.systemMsgView.delegate      = self;
        self.systemMsgView.layer.cornerRadius  = 8;
        self.systemMsgView.layer.borderWidth   = 1.0;
        self.systemMsgView.layer.borderColor   = [EZTheme hairlineColor].CGColor;
        self.systemMsgView.backgroundColor     = [EZTheme cardColor];
        self.systemMsgView.textColor           = [EZTheme primaryTextColor];
        self.systemMsgView.tintColor           = [EZTheme goldColor];
        self.systemMsgView.textContainerInset  = UIEdgeInsetsMake(8, 6, 8, 6);
        self.systemMsgView.scrollEnabled       = NO;
        self.systemMsgViewHeight               = minTextViewHeight;
        [self.scrollView addSubview:self.systemMsgView];
        y += minTextViewHeight + 10;

#ifdef DEBUG
        // ── Sliders (debug builds only — release builds use standard settings) ──
        self.tempLabel  = [self addLabel:@"Temperature: 0.70" y:&y];
        self.tempSlider = [self addSlider:w y:&y min:0 max:2];
        self.helperTempLabel  = [self addLabel:@"Helper Temperature: 0.20" y:&y];
        self.helperTempSlider = [self addSlider:w y:&y min:0 max:0.5f];
        self.freqLabel  = [self addLabel:@"Freq Penalty: 0.00" y:&y];
        self.freqSlider = [self addSlider:w y:&y min:-2 max:2];
#endif

        // ── Speed Mode ────────────────────────────────────────────────────────────
        [self addSection:@"⚡ Speed" y:&y];
        [self addLabel:@"Response speed:" y:&y];
        self.speedModeControl = [[UISegmentedControl alloc] initWithItems:@[@"Flex", @"Normal", @"Fast", @"Ultrafast"]];
        self.speedModeControl.frame = CGRectMake(20, y, w, 32);
        [self.scrollView addSubview:self.speedModeControl];
        y += 42;
        [self addLabel:@"Flex: slower, half price · Fast: 2× · Ultrafast: 6× (Sol & Astra only)" y:&y];

        // ── Web Search ────────────────────────────────────────────────────────────
        [self addSection:@"🌐 Web Search" y:&y];
        [self addLabel:@"Enable web search by default:" y:&y];
        self.webSearchSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(w - 30, y - 28, 51, 31)];
        self.webSearchSwitch.onTintColor = [EZTheme goldColor];
        [self.scrollView addSubview:self.webSearchSwitch];
        [self addLabel:@"Location hint (optional city):" y:&y];
        self.webLocationField = [self addField:w y:&y placeholder:@"e.g. Miami, FL"];

        // ── Helper Direct Answers ─────────────────────────────────────────────────
        [self addSection:@"⚡ Helper Direct Answers" y:&y];
        [self addLabel:@"Enable helper direct answers:" y:&y];
        self.helperDirectAnswersSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(w - 30, y - 28, 51, 31)];
        self.helperDirectAnswersSwitch.onTintColor = [EZTheme goldColor];
        [self.scrollView addSubview:self.helperDirectAnswersSwitch];

        // ── ElevenLabs TTS ────────────────────────────────────────────────────────
        [self addSection:@"🎙 ElevenLabs TTS" y:&y];
        [self addLabel:@"Voice ID (preset or cloned):" y:&y];
        self.elVoiceField = [self addField:w y:&y placeholder:@"Voice ID"];

        // Voice settings for text-to-speak: saved the moment a
        // slider moves, and sent with every TTS request (the text
        // to speak screen and chat speech both use them).
        self.elStabilityLabel  = [self addLabel:@"Stability: 0.50" y:&y];
        self.elStabilitySlider = [self addSlider:w y:&y min:0 max:1];
        self.elStabilitySlider.value = [EZTTSVoiceService savedStability];
        [self.elStabilitySlider addTarget:self action:@selector(elVoiceSettingChanged:) forControlEvents:UIControlEventValueChanged];

        self.elStyleLabel  = [self addLabel:@"Style: 0.00" y:&y];
        self.elStyleSlider = [self addSlider:w y:&y min:0 max:1];
        self.elStyleSlider.value = [EZTTSVoiceService savedStyle];
        [self.elStyleSlider addTarget:self action:@selector(elVoiceSettingChanged:) forControlEvents:UIControlEventValueChanged];

        self.elSimilarityLabel  = [self addLabel:@"Similarity: 0.75" y:&y];
        self.elSimilaritySlider = [self addSlider:w y:&y min:0 max:1];
        self.elSimilaritySlider.value = [EZTTSVoiceService savedSimilarityBoost];
        [self.elSimilaritySlider addTarget:self action:@selector(elVoiceSettingChanged:) forControlEvents:UIControlEventValueChanged];

        self.elSpeedLabel  = [self addLabel:@"Speed: 1.00" y:&y];
        self.elSpeedSlider = [self addSlider:w y:&y min:0.7f max:1.2f];
        self.elSpeedSlider.value = [EZTTSVoiceService savedSpeed];
        [self.elSpeedSlider addTarget:self action:@selector(elVoiceSettingChanged:) forControlEvents:UIControlEventValueChanged];

        [self addLabel:@"Speaker boost:" y:&y];
        self.elSpeakerBoostSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(w - 30, y - 28, 51, 31)];
        self.elSpeakerBoostSwitch.onTintColor = [EZTheme goldColor];
        self.elSpeakerBoostSwitch.on = [EZTTSVoiceService savedSpeakerBoost];
        [self.elSpeakerBoostSwitch addTarget:self action:@selector(elVoiceSettingChanged:) forControlEvents:UIControlEventValueChanged];
        [self.scrollView addSubview:self.elSpeakerBoostSwitch];

        [self addButton:@"↩️ Reset Voice Settings"
                  color:[UIColor systemGrayColor]
                 action:@selector(resetELVoiceSettings)
                      y:&y w:w];
        [self refreshELVoiceLabels];

        [self addButton:@"🔊 Open Text to Speech"
                  color:[UIColor systemCyanColor]
                 action:@selector(openTextToSpeech)
                      y:&y w:w];

        // ── ElevenLabs Voice Cloning ──────────────────────────────────────────────
        [self addSection:@"🎤 Voice Cloning (ElevenLabs)" y:&y];
        [self addLabel:@"Upload an audio sample to create a custom voice clone." y:&y];
        [self addButton:@"🎤 Voice Cloning & Management"
                  color:[UIColor systemPurpleColor]
                 action:@selector(openElevenLabsCloneVC)
                      y:&y w:w];

        // The app's voice features run on ElevenLabs; users who want their
        // own account go through the affiliate link (disclosed, as the
        // affiliate program's terms require).
        [self addButton:@"🎧 Get ElevenLabs"
                  color:[UIColor systemOrangeColor]
                 action:@selector(openElevenLabsAffiliate)
                      y:&y w:w];
        [self addLabel:@"Affiliate link — I may earn a commission at no extra cost to you." y:&y];

        y += 35;
/*
        // ── Sora Text-to-Video ────────────────────────────────────────────────────
        [self addSection:@"🎬 Sora Text-to-Video" y:&y];

        [self addLabel:@"Model:" y:&y];
        self.soraModelField = [self addField:w y:&y placeholder:@"sora-2"];
        self.soraModelField.userInteractionEnabled = NO;
        UIButton *soraModelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        soraModelBtn.frame = CGRectMake(w - 74, y - 50, 84, 40);
        [soraModelBtn setTitle:@"Choose" forState:UIControlStateNormal];
        [soraModelBtn addTarget:self action:@selector(pickSoraModel)
              forControlEvents:UIControlEventTouchUpInside];
        [self.scrollView addSubview:soraModelBtn];

        [self addLabel:@"Resolution:" y:&y];
        self.soraSizeField = [self addField:w y:&y placeholder:@"1280x720"];
        self.soraSizeField.userInteractionEnabled = NO;
        UIButton *soraResBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        soraResBtn.frame = CGRectMake(w - 74, y - 50, 84, 40);
        [soraResBtn setTitle:@"Choose" forState:UIControlStateNormal];
        [soraResBtn addTarget:self action:@selector(pickSoraResolution)
             forControlEvents:UIControlEventTouchUpInside];
        [self.scrollView addSubview:soraResBtn];

        self.soraDurationLabel = [self addLabel:
            @"Duration: 4s  (sora-2: 4/8/12/16s  •  sora-2-pro: 5/10/15/20s)" y:&y];
        self.soraDurationSlider = [self addSlider:w y:&y min:1 max:20];
        [self.soraDurationSlider addTarget:self action:@selector(updateVideoLabels)
                          forControlEvents:UIControlEventValueChanged];
*/
        // ── AI Memory ─────────────────────────────────────────────────────────────
        [self addSection:@"🧠 AI Memory" y:&y];
        y += 8;
        [self addButton:@"📖 View / Edit Memories"
                  color:[UIColor systemGreenColor]
                 action:@selector(openMemoriesViewer)
                      y:&y w:w];
        [self addButton:@"⭐ Memory Highlights"
                  color:[UIColor systemBlueColor]
                 action:@selector(openMemorySummary)
                      y:&y w:w];
        [self addButton:@"View Helper Stats"
                  color:[UIColor systemIndigoColor]
                 action:@selector(showHelperStats)
                      y:&y w:w];
        [self addButton:@"📄 Legal & Policies"
                  color:[UIColor systemIndigoColor]
                 action:@selector(openPolicies)
                      y:&y w:w];
        [self addButton:@"📬 Support & Feedback"
                  color:[UIColor systemTealColor]
                 action:@selector(openSupportRequest)
                      y:&y w:w];

#ifdef DEBUG
        // ── Slot Test Mode (debug builds, owner accounts only) ───────────
        // While on, this account's slot spins move its balance but write
        // no ledger or usage rows, so test play never reaches the admin
        // ledger, the slot leaderboards, or the win stats. The flag lives
        // server-side (set_ez_test_mode); the server only honors it for
        // the owner accounts, whatever this switch does.
        if ([@[ @"a9c287e7-12f7-49d9-9652-f17bc1b05241",
                @"fa3f4662-28c7-4298-b2e0-fe75877d978d",
                @"a90bf660-f5b1-42db-b5bb-b1ecc2daac5c",
                @"c91a9cfc-62b9-41b5-9b43-63a15945b1aa" ]
                containsObject:[EZAuthManager shared].userId ?: @""]) {
            [self addSection:@"🎰 Slot Test Mode" y:&y];
            [self addLabel:@"Test mode (no ledger / leaderboards):" y:&y];
            self.slotTestModeSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(w - 30, y - 28, 51, 31)];
            self.slotTestModeSwitch.onTintColor = [EZTheme goldColor];
            [self.slotTestModeSwitch addTarget:self action:@selector(slotTestModeToggled) forControlEvents:UIControlEventValueChanged];
            [self.scrollView addSubview:self.slotTestModeSwitch];
            [self refreshSlotTestMode];
        }
#endif

        self.scrollView.contentSize = CGSizeMake(self.view.frame.size.width, y + 30);
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Subscription
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)refreshSubscriptionDisplay {
        [[EZEntitlementManager shared] refreshSubscriptionStatusWithCompletion:
         ^(BOOL refreshed, NSInteger balance) {
            dispatch_async(dispatch_get_main_queue(), ^{
                EZEntitlementManager *entitlements = [EZEntitlementManager shared];
                NSString *tier   = entitlements.currentTier;
                NSString *status = entitlements.currentStatus;
                BOOL isActive = tier.length > 0 && [status isEqualToString:@"active"];

                if (!refreshed) {
                    self.subscriptionStatusLabel.text = @"⚠️ Unable to verify subscription";
                    self.subscriptionStatusLabel.textColor = [UIColor systemOrangeColor];
                } else if (isActive) {
                    self.subscriptionStatusLabel.text = [NSString stringWithFormat:
                        @"✅ Active — %@ plan", tier.capitalizedString];
                    self.subscriptionStatusLabel.textColor = [UIColor systemGreenColor];
                } else {
                    self.subscriptionStatusLabel.text = [status isEqualToString:@"coins_only"]
                        ? @"🪙 Coins only — no active subscription"
                        : @"❌ No active subscription";
                    self.subscriptionStatusLabel.textColor = [EZTheme secondaryTextColor];
                }
                self.coinBalanceLabel.text = [NSString stringWithFormat:
                    @"🪙 Coin balance: %ld", (long)balance];
            });
        }];
    }

#ifdef DEBUG
    - (void)slotTestModeRPC:(NSString *)name
                       body:(NSDictionary *)body
                 completion:(void (^)(NSNumber * _Nullable value))completion {
        NSString *token = [EZAuthManager shared].accessToken;
        if (!token.length) { if (completion) completion(nil); return; }
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/rest/v1/rpc/%@", EZSupabaseURL, name]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 30;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
       forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSNumber *value = nil;
            if (data.length) {
                // The RPCs return a bare true/false, and a top-level
                // JSON fragment only parses with AllowFragments —
                // without it the value was always nil and the switch
                // never reflected the server state.
                id json = [NSJSONSerialization JSONObjectWithData:data
                                                          options:NSJSONReadingAllowFragments
                                                            error:nil];
                if ([json isKindOfClass:NSNumber.class]) value = json;
            }
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(value); });
        }] resume];
    }

    - (void)refreshSlotTestMode {
        [self slotTestModeRPC:@"get_ez_test_mode" body:@{} completion:^(NSNumber *value) {
            if (value) self.slotTestModeSwitch.on = value.boolValue;
        }];
    }

    - (void)slotTestModeToggled {
        BOOL on = self.slotTestModeSwitch.on;
        [self slotTestModeRPC:@"set_ez_test_mode"
                         body:@{ @"p_enabled": @(on) }
                   completion:^(NSNumber *value) {
            // The server refuses non-owner accounts with NO; snap back.
            if (value && value.boolValue != on) self.slotTestModeSwitch.on = value.boolValue;
            if (!value) [self refreshSlotTestMode];
        }];
    }
#endif

- (void)refreshReferralCodeLabel {
    NSString *cached = [EZReferralManager cachedReferralCode];
    if (cached.length) {
        self.referralCodeLabel.text = [NSString stringWithFormat:@"Your referral code: %@", cached];
    }
    [EZReferralManager fetchReferralCodeWithCompletion:^(NSString *code) {
        if (code.length) {
            self.referralCodeLabel.text = [NSString stringWithFormat:@"Your referral code: %@", code];
        }
    }];
}

- (void)copyReferralCode {
    [EZReferralManager fetchReferralCodeWithCompletion:^(NSString *code) {
        if (!code.length) return;
        [UIPasteboard generalPasteboard].string = code;
        self.referralCodeLabel.text = [NSString stringWithFormat:@"Your referral code: %@ (copied)", code];
    }];
}

- (void)shareApp {
    [EZReferralManager fetchReferralCodeWithCompletion:^(NSString *code) {
        NSString *message = [EZReferralManager shareMessageWithReferralCode:code];
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[message] applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
        [self presentViewController:share animated:YES completion:nil];
    }];
}

- (void)loadReferralTemplate {
    NSString *cachePath = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"referral-card-template.jpg"];
    NSData *cached = [NSData dataWithContentsOfFile:cachePath];
    if (cached.length) {
        self.referralTemplateImage = [UIImage imageWithData:cached];
        [self refreshReferralCardPreview];
    }
    NSURL *url = [NSURL URLWithString:kEZReferralCardTemplateURL];
    if (!url) return;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (!data.length || error) return;
            [data writeToFile:cachePath atomically:YES];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.referralTemplateImage = [UIImage imageWithData:data];
                [strongSelf refreshReferralCardPreview];
            });
        }] resume];
}

- (void)refreshReferralCardPreview {
    if (!self.referralTemplateImage) return;
    self.referralCardView.image = [self referralCardImageWithCode:nil];
}

// Average color of a small patch of the template, used to blank the
// baked-in title and code so both can be redrawn for each user.
- (UIColor *)referralTemplateColorAtX:(CGFloat)fx y:(CGFloat)fy {
    UIImage *img = self.referralTemplateImage;
    if (!img) return [UIColor colorWithRed:0.04 green:0.10 blue:0.35 alpha:1.0];
    CGSize size = img.size;
    CGRect patch = CGRectMake((fx - 0.01) * size.width, (fy - 0.01) * size.height,
                              0.02 * size.width, 0.02 * size.height);
    UIGraphicsBeginImageContextWithOptions(patch.size, YES, 1.0);
    [img drawAtPoint:CGPointMake(-patch.origin.x, -patch.origin.y)];
    UIImage *crop = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, 1), YES, 1.0);
    [crop drawInRect:CGRectMake(0, 0, 1, 1)];
    UIImage *px = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    unsigned char rgba[4] = {10, 26, 89, 255};
    CGColorSpaceRef rgbSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, 1, 1, 8, 4, rgbSpace,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgbSpace);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), px.CGImage);
        CGContextRelease(ctx);
    }
    return [UIColor colorWithRed:rgba[0] / 255.0 green:rgba[1] / 255.0
                            blue:rgba[2] / 255.0 alpha:1.0];
}

// The shareable referral card: the template art with the wordmark
// redrawn the way the app brands it (gold EZ, white CompleteAI) and,
// when a code is given, that code in gold inside the box. With no
// code the box stays blank — that version is the Settings preview.
- (UIImage *)referralCardImageWithCode:(NSString *)code {
    UIImage *base = self.referralTemplateImage;
    if (!base) return nil;
    CGSize size = base.size;
    UIGraphicsBeginImageContextWithOptions(size, YES, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    [base drawInRect:CGRectMake(0, 0, size.width, size.height)];

    CGRect titleZone = CGRectMake(0.205 * size.width, 0.058 * size.height,
                                  0.570 * size.width, 0.112 * size.height);
    UIColor *above = [self referralTemplateColorAtX:0.49 y:0.045];
    UIColor *below = [self referralTemplateColorAtX:0.49 y:0.176];
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, titleZone);
    CGColorSpaceRef gradSpace = CGColorSpaceCreateDeviceRGB();
    CGGradientRef grad = CGGradientCreateWithColors(gradSpace,
        (CFArrayRef)@[(__bridge id)above.CGColor, (__bridge id)below.CGColor],
        (CGFloat[]){0, 1});
    CGColorSpaceRelease(gradSpace);
    CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, titleZone.origin.y),
                                CGPointMake(0, CGRectGetMaxY(titleZone)), 0);
    CGGradientRelease(grad);
    CGContextRestoreGState(ctx);

    UIFont *titleFont = [UIFont systemFontOfSize:0.082 * size.width weight:UIFontWeightBlack];
    NSDictionary *ezAttrs = @{ NSFontAttributeName: titleFont,
                               NSForegroundColorAttributeName: [EZTheme goldColor] };
    NSDictionary *restAttrs = @{ NSFontAttributeName: titleFont,
                                 NSForegroundColorAttributeName: [UIColor whiteColor] };
    CGSize ezSize = [@"EZ" sizeWithAttributes:ezAttrs];
    CGSize restSize = [@"CompleteAI" sizeWithAttributes:restAttrs];
    CGFloat titleX = (size.width - ezSize.width - restSize.width) / 2.0;
    CGFloat titleY = titleZone.origin.y + (titleZone.size.height - ezSize.height) / 2.0;
    [@"EZ" drawAtPoint:CGPointMake(titleX, titleY) withAttributes:ezAttrs];
    [@"CompleteAI" drawAtPoint:CGPointMake(titleX + ezSize.width, titleY) withAttributes:restAttrs];

    CGRect codeZone = CGRectMake(0.128 * size.width, 0.452 * size.height,
                                 0.712 * size.width, 0.170 * size.height);
    [[self referralTemplateColorAtX:0.135 y:0.54] setFill];
    UIRectFill(codeZone);
    if (code.length) {
        CGFloat fontSize = 0.150 * size.width;
        UIFont *codeFont = [UIFont systemFontOfSize:fontSize weight:UIFontWeightBlack];
        CGSize codeSize = [code sizeWithAttributes:@{ NSFontAttributeName: codeFont }];
        while (codeSize.width > codeZone.size.width * 0.94 && fontSize > 40) {
            fontSize -= 6;
            codeFont = [UIFont systemFontOfSize:fontSize weight:UIFontWeightBlack];
            codeSize = [code sizeWithAttributes:@{ NSFontAttributeName: codeFont }];
        }
        NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
        center.alignment = NSTextAlignmentCenter;
        NSDictionary *codeAttrs = @{ NSFontAttributeName: codeFont,
                                     NSForegroundColorAttributeName: [EZTheme goldColor],
                                     NSParagraphStyleAttributeName: center };
        CGRect textRect = CGRectMake(codeZone.origin.x,
                                     codeZone.origin.y + (codeZone.size.height - codeSize.height) / 2.0,
                                     codeZone.size.width, codeSize.height);
        [code drawInRect:textRect withAttributes:codeAttrs];
    }
    UIImage *card = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return card;
}

- (void)shareReferralCard {
    [EZReferralManager fetchReferralCodeWithCompletion:^(NSString *code) {
        UIImage *card = code.length ? [self referralCardImageWithCode:code] : nil;
        if (!card) { [self shareApp]; return; }
        [UIPasteboard generalPasteboard].image = card;
        NSString *message = [EZReferralManager shareMessageWithReferralCode:code];
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[card, message] applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
        [self presentViewController:share animated:YES completion:nil];
    }];
}

- (void)openElevenLabsAffiliate {
    NSURL *url = [NSURL URLWithString:[EZReferralManager elevenLabsAffiliateURL]];
    if (url) {
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }
}

- (void)openSubscribePage {
    [self openCoinStore:NO featureName:nil];
}

- (void)openCoinStore:(BOOL)showLowCoinsWarning featureName:(NSString * _Nullable)featureName {
    NSString *token = [EZAuthManager shared].accessToken;
    if (!token) {
        [self showAlert:@"Not logged in" message:@"Please sign in first."];
        return;
    }
    EZCoinStoreViewController *store = [[EZCoinStoreViewController alloc] init];
    store.showLowCoinsWarning  = showLowCoinsWarning;
    store.triggeringFeatureName = featureName;
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    // Refresh subscription display when store closes
    __weak typeof(self) weakSelf = self;
    nav.presentationController.delegate = (id<UIAdaptivePresentationControllerDelegate>)weakSelf;
    [self presentViewController:nav animated:YES completion:nil];
}

    - (void)safariViewControllerDidFinish:(SFSafariViewController *)controller {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self refreshSubscriptionDisplay];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"EZSubscriptionUpdated" object:nil];
        });
    }

    - (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
        // Called when EZCoinStoreViewController is dismissed — refresh balance
        [self refreshSubscriptionDisplay];
    }

    - (void)refreshSubscription {
        self.subscriptionStatusLabel.text      = @"Checking...";
        self.subscriptionStatusLabel.textColor = [EZTheme secondaryTextColor];
        [self refreshSubscriptionDisplay];
    }

    - (void)signOut {
        UIAlertController *confirm = [UIAlertController
            alertControllerWithTitle:@"Sign Out?"
                             message:@"You will need to sign in again to use EZCompleteAI."
                      preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Sign Out"
                                                   style:UIAlertActionStyleDestructive
                                                 handler:^(UIAlertAction *a) {
            [[EZAuthManager shared] signOut];
            [self dismissViewControllerAnimated:YES completion:^{
                UIWindow *window = [UIApplication sharedApplication].windows.firstObject;
                LoginViewController *loginVC = [[LoginViewController alloc] init];
                [UIView transitionWithView:window
                                  duration:0.3
                                   options:UIViewAnimationOptionTransitionCrossDissolve
                                animations:^{ window.rootViewController = loginVC; }
                                completion:nil];
            }];
        }]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                   style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:confirm animated:YES completion:nil];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - UITextViewDelegate (system prompt auto-expand)
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)textViewDidChange:(UITextView *)textView {
        if (textView != self.systemMsgView) return;
        [self resizeSystemMsgView];
    }

    - (void)resizeSystemMsgView {
        CGFloat w    = self.view.frame.size.width - 40;
        CGFloat minH = 80.0;

        CGSize sizeThatFits = [self.systemMsgView sizeThatFits:CGSizeMake(w, CGFLOAT_MAX)];
        CGFloat newH = MAX(minH, sizeThatFits.height);

        if (ABS(newH - self.systemMsgViewHeight) < 1.0) return;

        CGFloat delta        = newH - self.systemMsgViewHeight;
        self.systemMsgViewHeight = newH;

        CGRect tvFrame       = self.systemMsgView.frame;
        tvFrame.size.height  = newH;
        self.systemMsgView.frame = tvFrame;

        CGFloat tvBottom = CGRectGetMaxY(tvFrame);
        for (UIView *sub in self.scrollView.subviews) {
            if (sub == self.systemMsgView) continue;
            if (sub.frame.origin.y >= tvBottom - delta - 1) {
                CGRect f   = sub.frame;
                f.origin.y += delta;
                sub.frame  = f;
            }
        }

        CGSize cs   = self.scrollView.contentSize;
        cs.height  += delta;
        self.scrollView.contentSize = cs;
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - UI Helper Methods
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)addSection:(NSString *)title y:(CGFloat *)y {
        *y += 10;
        UILabel *label  = [[UILabel alloc] initWithFrame:
                           CGRectMake(20, *y, self.view.frame.size.width - 40, 28)];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5;
        label.text      = title;
        label.font      = [UIFont boldSystemFontOfSize:15];
        label.textColor = [EZTheme goldColor];
        [self.scrollView addSubview:label];
        *y += 34;
    }

    - (UILabel *)addLabel:(NSString *)text y:(CGFloat *)y {
        UILabel *label      = [[UILabel alloc] initWithFrame:
                               CGRectMake(20, *y, self.view.frame.size.width - 40, 20)];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5;
        label.text          = text;
        label.font          = [UIFont systemFontOfSize:13];
        label.textColor     = [EZTheme secondaryTextColor];
        label.numberOfLines = 0;
        [self.scrollView addSubview:label];
        *y += 22;
        return label;
    }

    - (UITextField *)addField:(CGFloat)width y:(CGFloat *)y placeholder:(NSString *)placeholder {
        UITextField *field  = [[UITextField alloc] initWithFrame:CGRectMake(20, *y, width, 40)];
        field.borderStyle   = UITextBorderStyleNone;
        field.backgroundColor = [EZTheme cardColor];
        field.textColor     = [EZTheme primaryTextColor];
        field.tintColor     = [EZTheme goldColor];
        field.layer.cornerRadius = 10;
        field.leftView      = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 0)];
        field.leftViewMode  = UITextFieldViewModeAlways;
        field.placeholder   = placeholder;
        field.delegate      = self;
        field.returnKeyType = UIReturnKeyDone;
        field.font          = [UIFont systemFontOfSize:14];
        [self.scrollView addSubview:field];
        *y += 50;
        return field;
    }

    - (UISlider *)addSlider:(CGFloat)width y:(CGFloat *)y min:(float)minVal max:(float)maxVal {
        UISlider *slider    = [[UISlider alloc] initWithFrame:CGRectMake(20, *y, width, 30)];
        slider.minimumValue = minVal;
        slider.maximumValue = maxVal;
        slider.minimumTrackTintColor = [EZTheme goldColor];
        slider.maximumTrackTintColor = [EZTheme hairlineColor];
        slider.thumbTintColor        = [EZTheme goldColor];
        [slider setThumbImage:[EZTheme sliderThumbImage] forState:UIControlStateNormal];
        [slider setThumbImage:[EZTheme sliderThumbImage] forState:UIControlStateHighlighted];
        [slider addTarget:self action:@selector(updateLabels)
         forControlEvents:UIControlEventValueChanged];
        [self.scrollView addSubview:slider];
        *y += 45;
        return slider;
    }

    - (UIButton *)addButton:(NSString *)title color:(UIColor *)color action:(SEL)action
                    y:(CGFloat *)y w:(CGFloat)width {
        UIButton *button          = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame              = CGRectMake(20, *y, width, 44);
        button.backgroundColor    = [EZTheme cardColor];
        button.layer.cornerRadius = 10;
        button.layer.borderWidth  = 1.0;
        button.layer.borderColor  = [EZTheme hairlineColor].CGColor;
        // The caller's color survives as the title color, resolved to its
        // dark-appearance variant so it stays readable on the navy card —
        // the rainbow of solid fills becomes quiet navy buttons whose
        // labels keep their identity (including red for removals).
        UIColor *ezTitleColor = [color resolvedColorWithTraitCollection:
            [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleDark]];
        [button setTitleColor:ezTitleColor forState:UIControlStateNormal];
        button.tintColor          = ezTitleColor;
        [button setTitle:title forState:UIControlStateNormal];
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        [self.scrollView addSubview:button];
        *y += 55;
        return button;
    }

    - (void)refreshELVoiceLabels {
        self.elStabilityLabel.text  = [NSString stringWithFormat:@"Stability: %.2f", self.elStabilitySlider.value];
        self.elStyleLabel.text      = [NSString stringWithFormat:@"Style: %.2f", self.elStyleSlider.value];
        self.elSimilarityLabel.text = [NSString stringWithFormat:@"Similarity: %.2f", self.elSimilaritySlider.value];
        self.elSpeedLabel.text      = [NSString stringWithFormat:@"Speed: %.2f", self.elSpeedSlider.value];
    }

    - (void)elVoiceSettingChanged:(id)sender {
        [EZTTSVoiceService saveStability:self.elStabilitySlider.value];
        [EZTTSVoiceService saveStyle:self.elStyleSlider.value];
        [EZTTSVoiceService saveSimilarityBoost:self.elSimilaritySlider.value];
        [EZTTSVoiceService saveSpeed:self.elSpeedSlider.value];
        [EZTTSVoiceService saveSpeakerBoost:self.elSpeakerBoostSwitch.isOn];
        [self refreshELVoiceLabels];
    }

    - (void)resetELVoiceSettings {
        [EZTTSVoiceService resetVoiceSettings];
        self.elStabilitySlider.value  = [EZTTSVoiceService savedStability];
        self.elStyleSlider.value      = [EZTTSVoiceService savedStyle];
        self.elSimilaritySlider.value = [EZTTSVoiceService savedSimilarityBoost];
        self.elSpeedSlider.value      = [EZTTSVoiceService savedSpeed];
        self.elSpeakerBoostSwitch.on  = [EZTTSVoiceService savedSpeakerBoost];
        [self refreshELVoiceLabels];
    }

    - (void)updateLabels {
#ifdef DEBUG
        self.tempLabel.text = [NSString stringWithFormat:@"Temperature: %.2f",
                               self.tempSlider.value];
        self.helperTempLabel.text = [NSString stringWithFormat:@"Helper Temperature: %.2f",
                                     self.helperTempSlider.value];
        self.freqLabel.text = [NSString stringWithFormat:@"Freq Penalty: %.2f",
                               self.freqSlider.value];
#endif
    }
/*
    - (void)updateVideoLabels {
        NSString *model = self.soraModelField.text ?: @"sora-2";
        BOOL      isPro = [model isEqualToString:@"sora-2-pro"];
        NSInteger raw   = (NSInteger)self.soraDurationSlider.value;

        NSArray<NSNumber *> *validDurations = isPro
            ? @[@5, @10, @15, @20]
            : @[@4, @8, @12, @16];

        NSInteger snapped  = validDurations.firstObject.integerValue;
        NSInteger bestDiff = NSIntegerMax;
        for (NSNumber *v in validDurations) {
            NSInteger diff = ABS(raw - v.integerValue);
            if (diff < bestDiff) { bestDiff = diff; snapped = v.integerValue; }
        }
        NSString *hint = isPro ? @"(5/10/15/20s)" : @"(4/8/12/16s)";
        self.soraDurationLabel.text = [NSString stringWithFormat:@"Duration: %lds %@",
                                       (long)snapped, hint];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Sora Model / Resolution Pickers
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)pickSoraModel {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"Sora Model"
                             message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
        NSDictionary *descriptions = @{
            @"sora-2":     @"Fast, flexible — 4/8/12/16s",
            @"sora-2-pro": @"High fidelity — 5/10/15/20s"
        };
        for (NSString *model in @[@"sora-2", @"sora-2-pro"]) {
            NSString *title = [NSString stringWithFormat:@"%@  (%@)", model, descriptions[model]];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *a) {
                self.soraModelField.text = model;
                [self updateVideoLabels];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:sheet animated:YES completion:nil];
    }

    - (void)pickSoraResolution {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"Video Size"
                             message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
        NSDictionary *descriptions = @{
            @"1280x720":  @"Landscape 720p  (recommended)",
            @"1792x1024": @"Landscape wide  (cinematic)",
            @"720x1280":  @"Portrait 720p   (social/reels)",
            @"1024x1792": @"Portrait tall   (stories)"
        };
        for (NSString *res in @[@"1280x720", @"1792x1024", @"720x1280", @"1024x1792"]) {
            NSString *title = [NSString stringWithFormat:@"%@  —  %@", res, descriptions[res]];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *a) {
                self.soraSizeField.text = res;
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:sheet animated:YES completion:nil];
    }
***/

    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - ElevenLabs Voice Fetching
    // ─────────────────────────────────────────────────────────────────────────────


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Memory & Stats Actions
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)openElevenLabsCloneVC {
        ElevenLabsCloneViewController *vc = [[ElevenLabsCloneViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
                                       initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)openSupportRequest {
        SupportRequestViewController *vc = [[SupportRequestViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
                                       initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)openTextToSpeech {
        TextToSpeechViewController *vc = [[TextToSpeechViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
                                       initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)openMemoriesViewer {
        MemoriesViewController *vc = [[MemoriesViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
                                       initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)openMemorySummary {
        EZMemorySummaryViewController *vc = [[EZMemorySummaryViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
                                       initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)showHelperStats {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"EZHelper Stats"
                             message:EZHelperStats()
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Copy"
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = EZHelperStats();
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                 style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Legal & Policies
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)refreshGitHubButton {
        __weak typeof(self) weakSelf = self;
        [[EZGitHubService sharedService] fetchStatusWithCompletion:^(BOOL connected, NSString *login, BOOL allowWrites, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || error) return;
            [strongSelf.githubButton setTitle:(connected ? @"Manage GitHub" : @"Connect GitHub")
                                     forState:UIControlStateNormal];
        }];
    }

    - (void)openGitHubSettings {
        EZGitHubSettingsViewController *githubVC = [EZGitHubSettingsViewController new];
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:githubVC];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }

    - (void)openPolicies {
        EZPoliciesViewController *policiesVC = [EZPoliciesViewController new];
        policiesVC.initialTab = EZPolicyTabTerms;
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:policiesVC];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [self presentViewController:nav animated:YES completion:nil];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Load / Save Settings
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)loadSettings {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

        // ── Non-sensitive settings ────────────────────────────────────────────────
        self.systemMsgView.text       = [defaults stringForKey:@"modelPreferences"] ?: @"";
#ifdef DEBUG
        self.tempSlider.value         = [defaults floatForKey:@"temperature"] ?: 0.7f;
        id helperTempRaw = [defaults objectForKey:kHelperTemperatureDefaultsKey];
        float helperTemp = [helperTempRaw respondsToSelector:@selector(floatValue)]
            ? [helperTempRaw floatValue] : 0.2f;
        self.helperTempSlider.value   = MIN(0.5f, MAX(0.0f, helperTemp));
        self.freqSlider.value         = [defaults floatForKey:@"frequency"];
#endif
        self.elVoiceField.text        = [defaults stringForKey:@"elevenVoiceID"];
        self.webSearchSwitch.on       = [defaults boolForKey:@"webSearchEnabled"];
        self.helperDirectAnswersSwitch.on = [defaults boolForKey:@"HelperDirectAnswersEnabled"];
        NSUInteger savedSpeedIdx      = [EZSpeedModeValues() indexOfObject:[defaults stringForKey:kSpeedModeDefaultsKey] ?: @"standard"];
        self.speedModeControl.selectedSegmentIndex = (savedSpeedIdx == NSNotFound) ? 1 : (NSInteger)savedSpeedIdx;
        self.webLocationField.text    = [defaults stringForKey:@"webSearchLocation"];
   //     self.soraModelField.text      = [defaults stringForKey:@"soraModel"]   ?: @"sora-2";
   //     self.soraSizeField.text       = [defaults stringForKey:@"soraSize"]    ?: @"1280x720";
     //  self.soraDurationSlider.value = (float)([defaults integerForKey:@"soraDuration"] ?: 4);

        [self updateLabels];
      //  [self updateVideoLabels];

        dispatch_async(dispatch_get_main_queue(), ^{
            [self resizeSystemMsgView];
        });
    }

    - (void)saveAndClose {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

        [defaults setObject:self.systemMsgView.text     forKey:@"modelPreferences"];
#ifdef DEBUG
        [defaults setFloat:self.tempSlider.value        forKey:@"temperature"];
        [defaults setFloat:self.helperTempSlider.value  forKey:kHelperTemperatureDefaultsKey];
        [defaults setFloat:self.freqSlider.value        forKey:@"frequency"];
#endif
        [defaults setObject:self.elVoiceField.text      forKey:@"elevenVoiceID"];
        [defaults setBool:self.webSearchSwitch.isOn     forKey:@"webSearchEnabled"];
        [defaults setBool:self.helperDirectAnswersSwitch.isOn forKey:@"HelperDirectAnswersEnabled"];
        [defaults setObject:EZSpeedModeValues()[(NSUInteger)self.speedModeControl.selectedSegmentIndex] forKey:kSpeedModeDefaultsKey];
        [defaults setObject:self.webLocationField.text  forKey:@"webSearchLocation"];
      //  [defaults setObject:self.soraModelField.text    forKey:@"soraModel"];
      //  [defaults setObject:self.soraSizeField.text     forKey:@"soraSize"];
      //  [defaults setInteger:(NSInteger)self.soraDurationSlider.value forKey:@"soraDuration"];
        [defaults synchronize];

        EZLog(EZLogLevelInfo, @"SETTINGS", @"Settings saved");
        [self dismissViewControllerAnimated:YES completion:nil];
    }


    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Utility
    // ─────────────────────────────────────────────────────────────────────────────

    - (void)showAlert:(NSString *)title message:(NSString *)message {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:title
                                 message:message
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                      style:UIAlertActionStyleDefault
                                                    handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    }


    // ─────────────────────────────────────────────────────────────────────────

    @end
