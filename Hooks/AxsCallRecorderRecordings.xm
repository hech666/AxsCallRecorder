// Clean-room recording browser only: this module never captures calls or imports audio.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dirent.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import "AxsCallRecorderSwitches.h"
#import "AxsCallRecorderPaths.h"
#import "AxsCallRecorderRecordingAccess.h"
#import "AxsCallRecorderPlaybackSession.h"
#import "AxsCallRecorderMetadata.h"
#import "AxsCallRecorderContactName.h"

@interface AxsCallRecorderRecording : NSObject
@property(nonatomic, copy) NSString *axs_callrecorder_name;
@property(nonatomic, strong) NSDate *axs_callrecorder_date;
@property(nonatomic) unsigned long long axs_callrecorder_size;
@property(nonatomic) unsigned long long axs_callrecorder_device;
@property(nonatomic) unsigned long long axs_callrecorder_inode;
@property(nonatomic, copy) NSString *axs_callrecorder_direction;
@property(nonatomic, copy) NSString *axs_callrecorder_number;
@property(nonatomic, copy) NSString *axs_callrecorder_contact;
@property(nonatomic, copy) NSString *axs_callrecorder_title;
@end
@implementation AxsCallRecorderRecording
@end

static NSString * const AxsCallRecorderRecordingsChanged = @"com.axs.callrecorder.preferences-changed";
static NSString * const AxsCallRecorderRecordingStateChanged = @"com.axs.callrecorder.call-recording-state";
static NSURL *AxsCallRecorderRecordingsURL(void) {
    // Shared user-data path is the real mobile Documents folder on every scheme.
    NSString *path = axs_callrecorder_recordingDirectory();
    return path.isAbsolutePath ? [NSURL fileURLWithPath:path isDirectory:YES] : nil;
}
static BOOL AxsCallRecorderOwnedRecordingName(NSString *name) {
    if (!name.length || ![name isEqualToString:name.lastPathComponent] || [name containsString:@"/"]) return NO;
    if ([name hasPrefix:@"AxsSpringTwelve-"] &&
        [@[@"mp3", @"m4a", @"mp4"] containsObject:name.pathExtension.lowercaseString])
        return name.stringByDeletingPathExtension.length > @"AxsSpringTwelve-".length;
    // Legacy ownership still requires an audio extension; arbitrary prefixed documents are excluded.
    return [name hasPrefix:@"SpringTwelve-"] && name.stringByDeletingPathExtension.length > @"SpringTwelve-".length &&
        [@[@"m4a", @"caf", @"wav", @"aif", @"aiff", @"mp3", @"aac"] containsObject:name.pathExtension.lowercaseString];
}
static NSError *AxsCallRecorderRecordingError(int code) {
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code ?: EIO userInfo:nil];
}
static int AxsCallRecorderOpenRecordingDirectory(NSError **error) {
    axs_callrecorder_consumeRecordingAccess();
    NSURL *url = AxsCallRecorderRecordingsURL();
    int descriptor = url ? open(url.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1;
    int code = descriptor < 0 ? (url ? errno : EINVAL) : 0;
    axs_callrecorder_accessLog("phone.directory-open", code);
    if (code == EPERM || code == EACCES) axs_callrecorder_requestRecordingAccess();
    if (code && error) *error = AxsCallRecorderRecordingError(code);
    return descriptor;
}
static BOOL AxsCallRecorderRecordingMatches(AxsCallRecorderRecording *record, const struct stat *info) {
    return S_ISREG(info->st_mode) && info->st_nlink == 1 &&
        (unsigned long long)info->st_dev == record.axs_callrecorder_device &&
        (unsigned long long)info->st_ino == record.axs_callrecorder_inode;
}
static NSArray<AxsCallRecorderRecording *> *AxsCallRecorderReadRecordingIndex(NSError **error) {
    int directory = AxsCallRecorderOpenRecordingDirectory(error);
    if (directory < 0) {
        if (error && (*error).code == ENOENT) *error = nil; // Missing folder is an empty index, not an import request.
        return @[];
    }
    DIR *stream = fdopendir(directory); // Owns the descriptor on success.
    if (!stream) {
        int code = errno; close(directory);
        if (error) *error = AxsCallRecorderRecordingError(code);
        return @[];
    }
    NSMutableArray *records = [NSMutableArray array];
    struct dirent *entry;
    int scanError = 0;
    for (;;) {
        errno = 0;
        entry = readdir(stream);
        if (!entry) { scanError = errno; break; }
        @autoreleasepool {
            NSString *name = [NSString stringWithUTF8String:entry->d_name];
            if (!AxsCallRecorderOwnedRecordingName(name)) continue; // No metadata/content access for other names.
            struct stat info;
            if (fstatat(directory, entry->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0 ||
                !S_ISREG(info.st_mode) || info.st_nlink != 1) continue;
            AxsCallRecorderRecording *record = [AxsCallRecorderRecording new];
            record.axs_callrecorder_name = name;
            record.axs_callrecorder_date = [NSDate dateWithTimeIntervalSince1970:info.st_mtimespec.tv_sec + info.st_mtimespec.tv_nsec / 1e9];
            record.axs_callrecorder_size = (unsigned long long)MAX((off_t)0, info.st_size);
            record.axs_callrecorder_device = (unsigned long long)info.st_dev;
            record.axs_callrecorder_inode = (unsigned long long)info.st_ino;
            NSDictionary *metadata = AxsCallRecorderReadMetadata(directory, name, &info);
            NSString *direction = metadata[@"direction"];
            record.axs_callrecorder_direction = [direction isEqualToString:@"outgoing"] ? @"拨出" :
                ([direction isEqualToString:@"incoming"] ? @"接入" : @"方向未知");
            record.axs_callrecorder_number = metadata[@"number"];
            record.axs_callrecorder_contact = AxsCallRecorderContactName(record.axs_callrecorder_number);
            NSString *identity = record.axs_callrecorder_contact.length ? record.axs_callrecorder_contact : record.axs_callrecorder_number;
            record.axs_callrecorder_title = identity.length ? [NSString stringWithFormat:@"%@ · %@", record.axs_callrecorder_direction, identity] :
                [NSString stringWithFormat:@"%@ · %@", record.axs_callrecorder_direction, name];
            [records addObject:record];
        }
    }
    closedir(stream);
    if (scanError && error) *error = AxsCallRecorderRecordingError(scanError);
    [records sortUsingComparator:^NSComparisonResult(AxsCallRecorderRecording *a, AxsCallRecorderRecording *b) {
        NSComparisonResult order = [b.axs_callrecorder_date compare:a.axs_callrecorder_date];
        return order == NSOrderedSame ? [a.axs_callrecorder_name compare:b.axs_callrecorder_name] : order;
    }];
    return records;
}
// Only generated, private temporary directories may be removed by this helper.
static void AxsCallRecorderRemoveRecordingSnapshot(NSURL *url) {
    if (!url) return;
    NSURL *parent = url.URLByDeletingLastPathComponent;
    if ([parent.lastPathComponent hasPrefix:@"AxsCallRecorder-Recording-"] &&
        [parent.URLByDeletingLastPathComponent.path.stringByStandardizingPath isEqualToString:NSTemporaryDirectory().stringByStandardizingPath])
        [[NSFileManager defaultManager] removeItemAtURL:parent error:NULL];
}
// Copy through an anchored, no-follow descriptor. Player/share never reopen a mutable source path.
static NSURL *AxsCallRecorderRecordingSnapshot(AxsCallRecorderRecording *record, NSError **error) {
    if (!AxsCallRecorderOwnedRecordingName(record.axs_callrecorder_name)) {
        if (error) *error = AxsCallRecorderRecordingError(EINVAL);
        return nil;
    }
    int directory = AxsCallRecorderOpenRecordingDirectory(error);
    if (directory < 0) return nil;
    int source = openat(directory, record.axs_callrecorder_name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    int code = source < 0 ? errno : 0;
    close(directory);
    struct stat before = {}, after = {};
    if (!code && fstat(source, &before) != 0) code = errno;
    if (!code && !AxsCallRecorderRecordingMatches(record, &before)) code = ESTALE;
    if (code) {
        if (source >= 0) close(source);
        if (error) *error = AxsCallRecorderRecordingError(code);
        return nil;
    }
    NSURL *folder = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:[@"AxsCallRecorder-Recording-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
    if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:NO
        attributes:@{NSFilePosixPermissions: @0700} error:error]) { close(source); return nil; }
    NSURL *copy = [folder URLByAppendingPathComponent:record.axs_callrecorder_name isDirectory:NO];
    int destination = open(copy.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (destination < 0) code = errno;
    char buffer[65536];
    off_t total = 0;
    while (!code) {
        ssize_t count = read(source, buffer, sizeof(buffer));
        if (count < 0) { if (errno == EINTR) continue; code = errno; break; }
        if (!count) break;
        total += count;
        if (total > before.st_size) { code = EBUSY; break; }
        ssize_t written = 0;
        while (written < count) {
            ssize_t amount = write(destination, buffer + written, (size_t)(count - written));
            if (amount < 0 && errno == EINTR) continue;
            if (amount <= 0) { code = amount < 0 ? errno : EIO; break; }
            written += amount;
        }
    }
    if (!code && fstat(source, &after) != 0) code = errno;
    if (!code && (total != before.st_size || after.st_size != before.st_size ||
        after.st_mtimespec.tv_sec != before.st_mtimespec.tv_sec || after.st_mtimespec.tv_nsec != before.st_mtimespec.tv_nsec)) code = EBUSY;
    close(source);
    if (destination >= 0 && close(destination) != 0 && !code) code = errno;
    if (code) {
        AxsCallRecorderRemoveRecordingSnapshot(copy);
        if (error) *error = AxsCallRecorderRecordingError(code);
        return nil;
    }
    return copy;
}
static BOOL AxsCallRecorderDeleteRecording(AxsCallRecorderRecording *record, NSError **error) {
    if (!AxsCallRecorderOwnedRecordingName(record.axs_callrecorder_name)) {
        if (error) *error = AxsCallRecorderRecordingError(EINVAL);
        return NO;
    }
    int directory = AxsCallRecorderOpenRecordingDirectory(error);
    if (directory < 0) return NO;
    struct stat info;
    int code = 0;
    const char *name = record.axs_callrecorder_name.fileSystemRepresentation;
    if (fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0) code = errno;
    else if (!AxsCallRecorderRecordingMatches(record, &info)) code = ESTALE;
    else if (unlinkat(directory, name, 0) != 0) code = errno; // Never recursive; never follows a link.
    close(directory);
    if (code && error) *error = AxsCallRecorderRecordingError(code);
    return code == 0;
}

@interface AxsCallRecorderRecordingListViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating, AVAudioPlayerDelegate> {
    UITableView *_axs_callrecorder_table;
    UISearchController *_axs_callrecorder_search;
    UILabel *_axs_callrecorder_empty;
    UILabel *_axs_callrecorder_nowPlaying;
    UILabel *_axs_callrecorder_time;
    UISlider *_axs_callrecorder_seek;
    UIButton *_axs_callrecorder_play;
    UIButton *_axs_callrecorder_stop;
    UIButton *_axs_callrecorder_share;
    NSDateFormatter *_axs_callrecorder_dates;
    NSArray<AxsCallRecorderRecording *> *_axs_callrecorder_records;
    NSArray<AxsCallRecorderRecording *> *_axs_callrecorder_filtered;
    AxsCallRecorderRecording *_axs_callrecorder_selected;
    AVAudioPlayer *_axs_callrecorder_player;
    AxsCallRecorderPlaybackSession *_axs_callrecorder_audioSession;
    NSURL *_axs_callrecorder_snapshot;
    NSTimer *_axs_callrecorder_timer;
    dispatch_queue_t _axs_callrecorder_io;
    NSUInteger _axs_callrecorder_loadToken;
    NSUInteger _axs_callrecorder_actionToken;
    NSString *_axs_callrecorder_indexError;
}
- (void)axs_callrecorder_openRecordingsFolder;
@end

@implementation AxsCallRecorderRecordingListViewController
- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        self.title = @"通话录音";
        _axs_callrecorder_records = @[];
        _axs_callrecorder_filtered = @[];
        _axs_callrecorder_io = dispatch_queue_create("com.axs.callrecorder.recordings.io", DISPATCH_QUEUE_SERIAL);
        _axs_callrecorder_audioSession = [AxsCallRecorderPlaybackSession new];
        __weak __typeof(self) weakSelf = self;
        _axs_callrecorder_audioSession.onCall = ^{
            [weakSelf axs_callrecorder_stopPlayback];
        };
    }
    return self;
}
- (UIButton *)axs_callrecorder_button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _axs_callrecorder_dates = [NSDateFormatter new];
    _axs_callrecorder_dates.dateStyle = NSDateFormatterMediumStyle;
    _axs_callrecorder_dates.timeStyle = NSDateFormatterShortStyle;
    _axs_callrecorder_search = [[UISearchController alloc] initWithSearchResultsController:nil];
    _axs_callrecorder_search.searchResultsUpdater = self;
    _axs_callrecorder_search.obscuresBackgroundDuringPresentation = NO;
    _axs_callrecorder_search.searchBar.placeholder = @"搜索文件名或日期";
    self.navigationItem.searchController = _axs_callrecorder_search;
    self.definesPresentationContext = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"打开录音目录"
        style:UIBarButtonItemStylePlain target:self action:@selector(axs_callrecorder_openRecordingsFolder)];
    _axs_callrecorder_table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _axs_callrecorder_table.dataSource = self;
    _axs_callrecorder_table.delegate = self;
    // Both edges already follow this controller's safe area; do not inset again for Phone's bars.
    _axs_callrecorder_table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _axs_callrecorder_table.rowHeight = UITableViewAutomaticDimension;
    _axs_callrecorder_table.estimatedRowHeight = 68;
    _axs_callrecorder_table.refreshControl = [UIRefreshControl new];
    [_axs_callrecorder_table.refreshControl addTarget:self action:@selector(axs_callrecorder_reload)
        forControlEvents:UIControlEventValueChanged];
    _axs_callrecorder_empty = [UILabel new];
    _axs_callrecorder_empty.numberOfLines = 0;
    _axs_callrecorder_empty.textAlignment = NSTextAlignmentCenter;
    _axs_callrecorder_empty.textColor = UIColor.secondaryLabelColor;
    _axs_callrecorder_empty.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _axs_callrecorder_empty.adjustsFontForContentSizeCategory = YES;
    _axs_callrecorder_table.backgroundView = _axs_callrecorder_empty;
    _axs_callrecorder_nowPlaying = [UILabel new];
    _axs_callrecorder_nowPlaying.numberOfLines = 2;
    _axs_callrecorder_nowPlaying.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    _axs_callrecorder_nowPlaying.adjustsFontForContentSizeCategory = YES;
    _axs_callrecorder_time = [UILabel new];
    _axs_callrecorder_time.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    _axs_callrecorder_time.textAlignment = NSTextAlignmentCenter;
    _axs_callrecorder_seek = [UISlider new];
    _axs_callrecorder_seek.accessibilityLabel = @"播放进度";
    [_axs_callrecorder_seek addTarget:self action:@selector(axs_callrecorder_seekChanged)
        forControlEvents:UIControlEventValueChanged];
    _axs_callrecorder_play = [self axs_callrecorder_button:@"播放" action:@selector(axs_callrecorder_togglePlayback)];
    _axs_callrecorder_stop = [self axs_callrecorder_button:@"停止" action:@selector(axs_callrecorder_stopPlayback)];
    _axs_callrecorder_share = [self axs_callrecorder_button:@"分享" action:@selector(axs_callrecorder_shareSelected)];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[_axs_callrecorder_play, _axs_callrecorder_stop, _axs_callrecorder_share]];
    buttons.distribution = UIStackViewDistributionFillEqually;
    UIStackView *player = [[UIStackView alloc] initWithArrangedSubviews:@[_axs_callrecorder_nowPlaying, _axs_callrecorder_seek, _axs_callrecorder_time, buttons]];
    player.axis = UILayoutConstraintAxisVertical;
    player.spacing = 4;
    player.layoutMarginsRelativeArrangement = YES;
    player.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(8, 16, 8, 16);
    _axs_callrecorder_table.translatesAutoresizingMaskIntoConstraints = NO;
    player.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_axs_callrecorder_table];
    [self.view addSubview:player];
    [NSLayoutConstraint activateConstraints:@[
        [_axs_callrecorder_table.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [_axs_callrecorder_table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_axs_callrecorder_table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_axs_callrecorder_table.bottomAnchor constraintEqualToAnchor:player.topAnchor],
        [player.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [player.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [player.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [buttons.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ]];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(axs_callrecorder_preferencesChanged:) name:AxsCallRecorderRecordingsChanged object:nil];
    [center addObserver:self selector:@selector(axs_callrecorder_preferencesChanged:) name:AxsCallRecorderRecordingStateChanged object:nil];
    [center addObserver:self selector:@selector(axs_callrecorder_suspend:) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(axs_callrecorder_preferencesChanged:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(axs_callrecorder_reload) name:AxsCallRecorderRecordingAccessReady object:nil];
    // Media playback must use the media volume and ignore the Ring/Silent switch.
    for (NSString *name in @[AVAudioSessionInterruptionNotification, AVAudioSessionRouteChangeNotification, AVAudioSessionMediaServicesWereResetNotification])
        [center addObserver:self selector:@selector(axs_callrecorder_audioChanged:) name:name object:nil];
    [self axs_callrecorder_updatePlayer];
    // Initial content must not depend on a pull-to-refresh or a forwarded child appearance.
    [self axs_callrecorder_reload];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_callrecorder_reload];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self axs_callrecorder_stopPlayback];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_axs_callrecorder_timer invalidate];
    _axs_callrecorder_player.delegate = nil;
    [_axs_callrecorder_player stop];
    [_axs_callrecorder_audioSession finish];
    _axs_callrecorder_audioSession.cellular.callEventHandler = nil;
    AxsCallRecorderRemoveRecordingSnapshot(_axs_callrecorder_snapshot);
}
- (void)axs_callrecorder_error:(NSString *)message {
    if (self.presentedViewController || !self.viewIfLoaded.window) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"通话录音" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)axs_callrecorder_reload {
    NSUInteger token = ++_axs_callrecorder_loadToken;
    BOOL enabled = AxsCallRecorderOn(@"callRecordingListEnabled");
    self.navigationItem.rightBarButtonItem.enabled = enabled;
    if (!enabled) {
        [self axs_callrecorder_stopPlayback];
        _axs_callrecorder_records = @[];
        _axs_callrecorder_indexError = nil;
        [self axs_callrecorder_filter];
        [_axs_callrecorder_table.refreshControl endRefreshing];
        return;
    }
    __weak AxsCallRecorderRecordingListViewController *weakSelf = self;
    dispatch_async(_axs_callrecorder_io, ^{
        @autoreleasepool {
            NSError *error = nil;
            NSArray *records = AxsCallRecorderReadRecordingIndex(&error);
            dispatch_async(dispatch_get_main_queue(), ^{
                AxsCallRecorderRecordingListViewController *owner = weakSelf;
                if (!owner || token != owner->_axs_callrecorder_loadToken) return;
                owner->_axs_callrecorder_records = AxsCallRecorderOn(@"callRecordingListEnabled") ? records : @[];
                owner->_axs_callrecorder_indexError = error.localizedDescription;
                [owner axs_callrecorder_filter];
                [owner->_axs_callrecorder_table.refreshControl endRefreshing];
            });
        }
    });
}
- (void)axs_callrecorder_filter {
    NSString *query = [_axs_callrecorder_search.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray *filtered = [NSMutableArray array];
    for (AxsCallRecorderRecording *record in _axs_callrecorder_records) {
        NSString *date = [_axs_callrecorder_dates stringFromDate:record.axs_callrecorder_date];
        if (!query.length || [record.axs_callrecorder_name rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound ||
            [record.axs_callrecorder_title rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound ||
            (record.axs_callrecorder_number.length && [record.axs_callrecorder_number rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) ||
            [date rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) [filtered addObject:record];
    }
    _axs_callrecorder_filtered = filtered;
    if (!AxsCallRecorderOn(@"callRecordingListEnabled")) _axs_callrecorder_empty.text = @"录音列表已关闭";
    else if (_axs_callrecorder_indexError.length) _axs_callrecorder_empty.text = [@"无法读取录音目录：\n" stringByAppendingString:_axs_callrecorder_indexError];
    else _axs_callrecorder_empty.text = query.length ? @"没有匹配的录音" : @"暂无兼容录音\n此实验工程兼容已有 SpringTwelve 录音文件。";
    _axs_callrecorder_empty.hidden = filtered.count != 0;
    [_axs_callrecorder_table reloadData];
}
- (void)updateSearchResultsForSearchController:(UISearchController *)searchController { [self axs_callrecorder_filter]; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return _axs_callrecorder_filtered.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AxsCallRecorderRecording"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AxsCallRecorderRecording"];
    AxsCallRecorderRecording *record = _axs_callrecorder_filtered[(NSUInteger)indexPath.row];
    cell.textLabel.text = record.axs_callrecorder_title;
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@ · %@ · %@",
        record.axs_callrecorder_number.length ? [record.axs_callrecorder_number stringByAppendingString:@"\n"] : @"",
        [_axs_callrecorder_dates stringFromDate:record.axs_callrecorder_date],
        [NSByteCountFormatter stringFromByteCount:(long long)record.axs_callrecorder_size countStyle:NSByteCountFormatterCountStyleFile],
        record.axs_callrecorder_name.pathExtension.uppercaseString];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ((NSUInteger)indexPath.row < _axs_callrecorder_filtered.count)
        [self axs_callrecorder_prepare:_axs_callrecorder_filtered[(NSUInteger)indexPath.row] share:NO];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ((NSUInteger)indexPath.row >= _axs_callrecorder_filtered.count || !AxsCallRecorderOn(@"callRecordingListEnabled")) return nil;
    AxsCallRecorderRecording *record = _axs_callrecorder_filtered[(NSUInteger)indexPath.row];
    __weak AxsCallRecorderRecordingListViewController *weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"删除"
        handler:^(UIContextualAction *action, UIView *view, void (^complete)(BOOL)) {
            complete(NO); // Confirmation happens before any filesystem mutation.
            [weakSelf axs_callrecorder_confirmDelete:record];
        }];
    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"分享"
        handler:^(UIContextualAction *action, UIView *view, void (^complete)(BOOL)) {
            complete(YES);
            [weakSelf axs_callrecorder_prepare:record share:YES];
        }];
    UISwipeActionsConfiguration *configuration = [UISwipeActionsConfiguration configurationWithActions:@[remove, share]];
    configuration.performsFirstActionWithFullSwipe = NO;
    return configuration;
}
- (void)axs_callrecorder_confirmDelete:(AxsCallRecorderRecording *)record {
    if (!AxsCallRecorderOn(@"callRecordingListEnabled") || self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除此录音？" message:record.axs_callrecorder_name preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak AxsCallRecorderRecordingListViewController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        AxsCallRecorderRecordingListViewController *owner = weakSelf;
        if (!owner || !AxsCallRecorderOn(@"callRecordingListEnabled")) return;
        // Cancel pending playback/export too, so deletion cannot resurrect a stale selection.
        [owner axs_callrecorder_stopPlayback];
        dispatch_async(owner->_axs_callrecorder_io, ^{
            NSError *error = nil;
            if (AxsCallRecorderOn(@"callRecordingListEnabled")) AxsCallRecorderDeleteRecording(record, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf axs_callrecorder_reload];
                if (error) [weakSelf axs_callrecorder_error:error.localizedDescription];
            });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)axs_callrecorder_preferencesChanged:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self axs_callrecorder_preferencesChanged:note]; });
        return;
    }
    if (!AxsCallRecorderOn(@"callRecordingListEnabled")) [self axs_callrecorder_stopPlayback];
    if (self.isViewLoaded) [self axs_callrecorder_reload];
}
- (void)axs_callrecorder_suspend:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self axs_callrecorder_suspend:note]; });
        return;
    }
    [self axs_callrecorder_stopPlayback];
}
- (void)axs_callrecorder_audioChanged:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self axs_callrecorder_audioChanged:note]; });
        return;
    }
    if ([note.name isEqualToString:AVAudioSessionInterruptionNotification]) {
        if ([note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] != AVAudioSessionInterruptionTypeBegan) return;
        // The system/another audio owner is taking over. Do not deactivate it.
        [_axs_callrecorder_audioSession abandon];
        [self axs_callrecorder_stopPlayback];
    } else if ([note.name isEqualToString:AVAudioSessionMediaServicesWereResetNotification]) {
        [_axs_callrecorder_audioSession abandon];
        [self axs_callrecorder_stopPlayback];
    } else {
        AVAudioSessionRouteChangeReason reason = (AVAudioSessionRouteChangeReason)[note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        // Our category change can arrive asynchronously, after play() has begun.
        if (reason == AVAudioSessionRouteChangeReasonCategoryChange) {
            if (!_axs_callrecorder_audioSession.owned || _axs_callrecorder_audioSession.acquiring || _axs_callrecorder_audioSession.releasing || [_axs_callrecorder_audioSession matches]) return;
            [_axs_callrecorder_audioSession abandon];
            [self axs_callrecorder_stopPlayback];
        } else if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
            [_axs_callrecorder_player pause]; // Unplugging headphones must not leak playback to speaker.
            [_axs_callrecorder_audioSession finish];
            [self axs_callrecorder_updatePlayer];
        }
    }
}
- (void)axs_callrecorder_prepare:(AxsCallRecorderRecording *)record share:(BOOL)share {
    if (!AxsCallRecorderOn(@"callRecordingListEnabled") || self.presentedViewController) return;
    if (!share) [self axs_callrecorder_stopPlayback];
    NSUInteger token = ++_axs_callrecorder_actionToken;
    __weak AxsCallRecorderRecordingListViewController *weakSelf = self;
    dispatch_async(_axs_callrecorder_io, ^{
        @autoreleasepool {
            NSError *error = nil;
            NSURL *snapshot = AxsCallRecorderOn(@"callRecordingListEnabled") ? AxsCallRecorderRecordingSnapshot(record, &error) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                AxsCallRecorderRecordingListViewController *owner = weakSelf;
                if (!owner || token != owner->_axs_callrecorder_actionToken || !AxsCallRecorderOn(@"callRecordingListEnabled") || !owner.viewIfLoaded.window) {
                    AxsCallRecorderRemoveRecordingSnapshot(snapshot);
                    return;
                }
                if (!snapshot) { [owner axs_callrecorder_error:error.localizedDescription ?: @"无法读取此录音，请刷新后重试。"]; return; }
                if (share) {
                    if (owner.presentedViewController) { AxsCallRecorderRemoveRecordingSnapshot(snapshot); return; }
                    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[snapshot] applicationActivities:nil];
                    activity.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *activityError) {
                        AxsCallRecorderRemoveRecordingSnapshot(snapshot);
                    };
                    activity.popoverPresentationController.sourceView = owner.view;
                    activity.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(owner.view.bounds), CGRectGetMaxY(owner.view.bounds) - 40, 1, 1);
                    [owner presentViewController:activity animated:YES completion:nil];
                } else {
                    // Runtime lookup avoids requiring an AVFoundation Makefile/linker change.
                    static Class AxsCallRecorderAudioPlayerClass;
                    static dispatch_once_t once;
                    dispatch_once(&once, ^{
                        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_LOCAL);
                        AxsCallRecorderAudioPlayerClass = NSClassFromString(@"AVAudioPlayer");
                    });
                    NSError *playerError = nil;
                    AVAudioPlayer *player = [(AVAudioPlayer *)[AxsCallRecorderAudioPlayerClass alloc] initWithContentsOfURL:snapshot error:&playerError];
                    if (!player) {
                        AxsCallRecorderRemoveRecordingSnapshot(snapshot);
                        [owner axs_callrecorder_error:playerError.localizedDescription ?: @"系统无法解码此录音。"];
                        return;
                    }
                    owner->_axs_callrecorder_selected = record;
                    owner->_axs_callrecorder_snapshot = snapshot;
                    owner->_axs_callrecorder_player = player;
                    player.delegate = owner;
                    NSError *sessionError = nil;
                    BOOL sessionReady = [owner->_axs_callrecorder_audioSession begin:&sessionError];
                    if (token != owner->_axs_callrecorder_actionToken || owner->_axs_callrecorder_player != player) return;
                    if (!sessionReady) {
                        [owner axs_callrecorder_stopPlayback];
                        [owner axs_callrecorder_error:sessionError.localizedDescription ?: @"媒体播放会话暂不可用，请在挂断后重试。"];
                        return;
                    }
                    if (![player play]) {
                        [owner axs_callrecorder_stopPlayback];
                        [owner axs_callrecorder_error:@"无法开始播放；请确认电话音频会话当前可用。"];
                        return;
                    }
                    owner->_axs_callrecorder_timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
                        [weakSelf axs_callrecorder_updatePlayer];
                    }];
                    [NSRunLoop.mainRunLoop addTimer:owner->_axs_callrecorder_timer forMode:NSRunLoopCommonModes];
                    [owner axs_callrecorder_updatePlayer];
                }
            });
        }
    });
}
- (void)axs_callrecorder_togglePlayback {
    if (!AxsCallRecorderOn(@"callRecordingListEnabled")) { [self axs_callrecorder_stopPlayback]; return; }
    if (_axs_callrecorder_player.isPlaying) {
        [_axs_callrecorder_player pause];
        [_axs_callrecorder_audioSession finish];
    } else if (_axs_callrecorder_player) {
        NSError *error = nil;
        AVAudioPlayer *player = _axs_callrecorder_player;
        NSUInteger token = _axs_callrecorder_actionToken;
        BOOL ready = [_axs_callrecorder_audioSession begin:&error];
        if (token != _axs_callrecorder_actionToken || player != _axs_callrecorder_player) return;
        if (!ready || ![player play]) {
            [player pause];
            [_axs_callrecorder_audioSession finish];
            [self axs_callrecorder_error:error.localizedDescription ?: @"无法恢复播放。"];
        }
    }
    [self axs_callrecorder_updatePlayer];
}
- (void)axs_callrecorder_stopPlayback {
    ++_axs_callrecorder_actionToken;
    [_axs_callrecorder_timer invalidate];
    _axs_callrecorder_timer = nil;
    _axs_callrecorder_player.delegate = nil;
    [_axs_callrecorder_player stop];
    _axs_callrecorder_player = nil;
    [_axs_callrecorder_audioSession finish];
    _axs_callrecorder_selected = nil;
    AxsCallRecorderRemoveRecordingSnapshot(_axs_callrecorder_snapshot);
    _axs_callrecorder_snapshot = nil;
    [self axs_callrecorder_updatePlayer];
}
- (void)axs_callrecorder_seekChanged {
    if (AxsCallRecorderOn(@"callRecordingListEnabled") && _axs_callrecorder_player)
        _axs_callrecorder_player.currentTime = _axs_callrecorder_seek.value;
    [self axs_callrecorder_updatePlayer];
}
- (void)axs_callrecorder_shareSelected {
    if (_axs_callrecorder_selected) [self axs_callrecorder_prepare:_axs_callrecorder_selected share:YES];
}
- (void)axs_callrecorder_updatePlayer {
    BOOL available = _axs_callrecorder_player != nil && AxsCallRecorderOn(@"callRecordingListEnabled");
    _axs_callrecorder_play.enabled = available;
    _axs_callrecorder_stop.enabled = available;
    _axs_callrecorder_share.enabled = available;
    _axs_callrecorder_seek.enabled = available;
    [_axs_callrecorder_play setTitle:_axs_callrecorder_player.isPlaying ? @"暂停" : @"播放" forState:UIControlStateNormal];
    _axs_callrecorder_nowPlaying.text = _axs_callrecorder_selected.axs_callrecorder_title ?: @"选择录音以播放；左滑可分享或删除";
    NSTimeInterval duration = MAX(0, _axs_callrecorder_player.duration);
    NSTimeInterval elapsed = MAX(0, _axs_callrecorder_player.currentTime);
    if (!isfinite(duration)) duration = 0;
    if (!isfinite(elapsed)) elapsed = 0;
    _axs_callrecorder_seek.maximumValue = (float)MAX(1, duration);
    if (!_axs_callrecorder_seek.isTracking) _axs_callrecorder_seek.value = (float)elapsed;
    _axs_callrecorder_time.text = [NSString stringWithFormat:@"%02lld:%02lld / %02lld:%02lld",
        (long long)elapsed / 60, (long long)elapsed % 60, (long long)duration / 60, (long long)duration % 60];
}
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (player != self->_axs_callrecorder_player) return;
        [self axs_callrecorder_stopPlayback];
        if (!flag) [self axs_callrecorder_error:@"录音播放未能完成。"];
    });
}
- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (player != self->_axs_callrecorder_player) return;
        [self axs_callrecorder_stopPlayback];
        [self axs_callrecorder_error:error.localizedDescription ?: @"录音解码失败。"];
    });
}
- (void)axs_callrecorder_openRecordingsFolder {
    if (!AxsCallRecorderOn(@"callRecordingListEnabled") || self.presentedViewController) return;
    // Filza has its own sandbox/permissions. Do not gate its URL on Phone's directory access.
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = @"filza";
    components.host = @"";
    components.path = axs_callrecorder_recordingDirectory();
    [[UIApplication sharedApplication] openURL:components.URL options:@{} completionHandler:^(BOOL success) {
        if (!success) dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_callrecorder_error:@"无法打开 Filza，请确认已安装 Filza。"];
        });
    }];
}
@end

// Replace a real Phone tab entry, never a view laid over the native navigation stack.
// Private identity evidence: docs/phone-tabs.md and mutool-audit/list-tabs.md.
// The role values below are OUR enum, not Phone's private tab integers.
typedef NS_ENUM(NSInteger, AxsCallRecorderRecordingTabRole) {
    AxsCallRecorderRecordingTabUnknown,
    AxsCallRecorderRecordingTabFavorites,
    AxsCallRecorderRecordingTabVoicemail
};

@interface PhoneTabBarController : UITabBarController
@end

// This browser never pushes screens: playback is inline and share/folder UI is modal.
// Phone's reselect/reset code must not install its native root into our navigation controller.
@interface AxsCallRecorderRecordingNavigationController : UINavigationController
@property(nonatomic, strong) UIViewController *axs_callrecorder_recordingRoot;
@end
@implementation AxsCallRecorderRecordingNavigationController
- (instancetype)initWithRootViewController:(UIViewController *)root {
    self = [super initWithRootViewController:root];
    if (self) _axs_callrecorder_recordingRoot = root;
    return self;
}
- (void)setViewControllers:(NSArray<UIViewController *> *)controllers {
    [super setViewControllers:self.axs_callrecorder_recordingRoot ? @[self.axs_callrecorder_recordingRoot] : controllers];
}
- (void)setViewControllers:(NSArray<UIViewController *> *)controllers animated:(BOOL)animated {
    [super setViewControllers:self.axs_callrecorder_recordingRoot ? @[self.axs_callrecorder_recordingRoot] : controllers animated:animated];
}
- (void)pushViewController:(UIViewController *)controller animated:(BOOL)animated {
    if (!self.axs_callrecorder_recordingRoot) [super pushViewController:controller animated:animated];
}
- (UIViewController *)popViewControllerAnimated:(BOOL)animated {
    if (self.axs_callrecorder_recordingRoot) return nil;
    return [super popViewControllerAnimated:animated];
}
- (NSArray<UIViewController *> *)popToRootViewControllerAnimated:(BOOL)animated {
    if (self.axs_callrecorder_recordingRoot) return @[];
    return [super popToRootViewControllerAnimated:animated];
}
- (NSArray<UIViewController *> *)popToViewController:(UIViewController *)controller animated:(BOOL)animated {
    if (self.axs_callrecorder_recordingRoot) return @[];
    return [super popToViewController:controller animated:animated];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.interactivePopGestureRecognizer.enabled = NO;
}
@end

@class AxsCallRecorderRecordingTabDelegate;
@interface AxsCallRecorderRecordingTabEntry : NSObject
@property(nonatomic, strong) UIViewController *axs_callrecorder_original;
@property(nonatomic, strong) UINavigationController *axs_callrecorder_replacement;
@property(nonatomic) AxsCallRecorderRecordingTabRole axs_callrecorder_role;
@end
@implementation AxsCallRecorderRecordingTabEntry
@end

@interface AxsCallRecorderRecordingTabState : NSObject
@property(nonatomic, copy) NSArray<AxsCallRecorderRecordingTabEntry *> *axs_callrecorder_entries;
@property(nonatomic) BOOL axs_callrecorder_applying;
@property(nonatomic, strong) UIViewController *axs_callrecorder_pendingSelection;
@property(nonatomic, strong) AxsCallRecorderRecordingTabDelegate *axs_callrecorder_delegate;
@end
@implementation AxsCallRecorderRecordingTabState
@end

static char AxsCallRecorderRecordingTabStateKey;
static NSHashTable<UITabBarController *> *AxsCallRecorderRecordingTabOwners;
static NSMutableArray *AxsCallRecorderRecordingObservers;
static BOOL AxsCallRecorderRecordingTabHooksInstalled;

static BOOL AxsCallRecorderRecordingTabDisabled(AxsCallRecorderRecordingTabRole role) {
    // Standalone owns no PhoneTabs settings. Another tweak may remove a native tab;
    // replacement still operates only on actual incoming controllers, never restores it.
    return NO;
}
static BOOL AxsCallRecorderRecordingShouldReplace(AxsCallRecorderRecordingTabRole role) {
    if (!AxsCallRecorderOn(@"callRecordingListEnabled") || AxsCallRecorderRecordingTabDisabled(role)) return NO;
    if (role == AxsCallRecorderRecordingTabFavorites) return AxsCallRecorderOn(@"captureReplaceFavoritesTab");
    if (role == AxsCallRecorderRecordingTabVoicemail) return AxsCallRecorderOn(@"captureReplaceVoicemailTab");
    return NO;
}
static AxsCallRecorderRecordingTabRole AxsCallRecorderRecordingRole(UIViewController *controller, NSUInteger depth) {
    if (!controller || depth > 4 || [controller isKindOfClass:AxsCallRecorderRecordingListViewController.class])
        return AxsCallRecorderRecordingTabUnknown;
    // These four concrete classes are backed by Capture's actual registration sites.
    NSArray *names = @[@"MPFavoritesTableViewController", @"MPVoicemailTableViewController",
        @"PHVoicemailInboxListViewController", @"VMVoicemailListViewController"];
    for (NSUInteger index = 0; index < names.count; index++) {
        Class target = NSClassFromString(names[index]);
        if (target && [controller isKindOfClass:target])
            return index == 0 ? AxsCallRecorderRecordingTabFavorites : AxsCallRecorderRecordingTabVoicemail;
    }
    // Evidence-backed semantic fallback, ONLY inside an actual Phone tab's root hierarchy.
    // No guessed private class list, translated titles, item tags, or tab integer mapping.
    NSString *name = NSStringFromClass(controller.class);
    NSString *bundle = [NSBundle bundleForClass:controller.class].bundleIdentifier;
    if ([bundle hasPrefix:@"com.apple."] && ![name containsString:@"CarPlay"]) {
        if ([name containsString:@"Voicemail"]) return AxsCallRecorderRecordingTabVoicemail;
        if ([name containsString:@"Favorites"]) return AxsCallRecorderRecordingTabFavorites;
    }
    NSArray *children = [controller isKindOfClass:UINavigationController.class]
        ? (((UINavigationController *)controller).viewControllers.firstObject
            ? @[((UINavigationController *)controller).viewControllers.firstObject] : @[])
        : controller.childViewControllers;
    AxsCallRecorderRecordingTabRole result = AxsCallRecorderRecordingTabUnknown;
    for (UIViewController *child in children) {
        AxsCallRecorderRecordingTabRole role = AxsCallRecorderRecordingRole(child, depth + 1);
        if (role && result && role != result) return AxsCallRecorderRecordingTabUnknown; // Ambiguous wrapper: fail closed.
        if (role) result = role;
    }
    return result;
}
static AxsCallRecorderRecordingTabState *AxsCallRecorderRecordingState(UITabBarController *owner) {
    AxsCallRecorderRecordingTabState *state = objc_getAssociatedObject(owner, &AxsCallRecorderRecordingTabStateKey);
    if (!state && (AxsCallRecorderRecordingShouldReplace(AxsCallRecorderRecordingTabFavorites) ||
                   AxsCallRecorderRecordingShouldReplace(AxsCallRecorderRecordingTabVoicemail))) {
        state = [AxsCallRecorderRecordingTabState new];
        state.axs_callrecorder_entries = @[];
        objc_setAssociatedObject(owner, &AxsCallRecorderRecordingTabStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}
static AxsCallRecorderRecordingTabEntry *AxsCallRecorderRecordingEntry(NSArray<AxsCallRecorderRecordingTabEntry *> *entries,
                                                                    UIViewController *controller) {
    for (AxsCallRecorderRecordingTabEntry *entry in entries)
        if (controller == entry.axs_callrecorder_original || controller == entry.axs_callrecorder_replacement) return entry;
    return nil;
}
static UIViewController *AxsCallRecorderRecordingResolve(UIViewController *controller,
    NSArray<AxsCallRecorderRecordingTabEntry *> *before, NSArray<AxsCallRecorderRecordingTabEntry *> *after) {
    AxsCallRecorderRecordingTabEntry *old = AxsCallRecorderRecordingEntry(before, controller);
    UIViewController *original = old ? old.axs_callrecorder_original : controller;
    AxsCallRecorderRecordingTabEntry *entry = AxsCallRecorderRecordingEntry(after, original);
    return entry ? entry.axs_callrecorder_replacement : original;
}
@interface AxsCallRecorderRecordingTabDelegate : NSObject <UITabBarControllerDelegate>
@property(nonatomic, weak) UITabBarController *axs_callrecorder_owner;
@property(nonatomic, weak) id<UITabBarControllerDelegate> axs_callrecorder_original;
@end
@implementation AxsCallRecorderRecordingTabDelegate
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.axs_callrecorder_original respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id original = self.axs_callrecorder_original;
    return [original respondsToSelector:selector] ? original : [super forwardingTargetForSelector:selector];
}
- (BOOL)axs_callrecorder_manages:(UIViewController *)controller {
    AxsCallRecorderRecordingTabState *state = objc_getAssociatedObject(self.axs_callrecorder_owner, &AxsCallRecorderRecordingTabStateKey);
    AxsCallRecorderRecordingTabEntry *entry = AxsCallRecorderRecordingEntry(state.axs_callrecorder_entries, controller);
    return entry && controller == entry.axs_callrecorder_replacement;
}
- (BOOL)tabBarController:(UITabBarController *)owner shouldSelectViewController:(UIViewController *)controller {
    if (owner == self.axs_callrecorder_owner && [self axs_callrecorder_manages:controller])
        return owner.selectedViewController != controller; // Consume RESELECT before native pop/reset handlers.
    id<UITabBarControllerDelegate> original = self.axs_callrecorder_original;
    return [original respondsToSelector:_cmd] ? [original tabBarController:owner shouldSelectViewController:controller] : YES;
}
- (void)tabBarController:(UITabBarController *)owner didSelectViewController:(UIViewController *)controller {
    if (owner == self.axs_callrecorder_owner && [self axs_callrecorder_manages:controller]) return;
    id<UITabBarControllerDelegate> original = self.axs_callrecorder_original;
    if ([original respondsToSelector:_cmd]) [original tabBarController:owner didSelectViewController:controller];
}
- (id<UIViewControllerAnimatedTransitioning>)tabBarController:(UITabBarController *)owner
    animationControllerForTransitionFromViewController:(UIViewController *)from toViewController:(UIViewController *)to {
    if (owner == self.axs_callrecorder_owner && ([self axs_callrecorder_manages:from] || [self axs_callrecorder_manages:to])) return nil;
    id<UITabBarControllerDelegate> original = self.axs_callrecorder_original;
    return [original respondsToSelector:_cmd]
        ? [original tabBarController:owner animationControllerForTransitionFromViewController:from toViewController:to] : nil;
}
@end
static void AxsCallRecorderUpdateRecordingDelegate(UITabBarController *owner, AxsCallRecorderRecordingTabState *state) {
    AxsCallRecorderRecordingTabDelegate *proxy = state.axs_callrecorder_delegate;
    if (state.axs_callrecorder_entries.count) {
        if (!proxy) {
            proxy = [AxsCallRecorderRecordingTabDelegate new];
            proxy.axs_callrecorder_owner = owner;
            proxy.axs_callrecorder_original = owner.delegate;
            state.axs_callrecorder_delegate = proxy;
        }
        if (owner.delegate != proxy) owner.delegate = proxy;
    } else if (proxy) {
        // Restoring nil is intentional. Native delegate is weak, exactly like UIKit's property.
        if (owner.delegate == proxy) owner.delegate = proxy.axs_callrecorder_original;
        state.axs_callrecorder_delegate = nil;
    }
}
static void AxsCallRecorderRetireRecordingEntry(AxsCallRecorderRecordingTabEntry *entry) {
    // Only our own UI is touched; the retained native controller/nav items were never edited.
    AxsCallRecorderRecordingListViewController *list =
        (AxsCallRecorderRecordingListViewController *)entry.axs_callrecorder_replacement.viewControllers.firstObject;
    if (list.isViewLoaded) {
        list.navigationItem.searchController.active = NO;
        [list axs_callrecorder_stopPlayback]; // Also invalidates an in-flight playback/share snapshot.
    }
    if (entry.axs_callrecorder_replacement.presentedViewController)
        [entry.axs_callrecorder_replacement dismissViewControllerAnimated:NO completion:nil];
}
static NSArray<UIViewController *> *AxsCallRecorderRecordingTabs(UITabBarController *owner,
    NSArray<UIViewController *> *incoming, AxsCallRecorderRecordingTabState *state) {
    NSMutableArray *tabs = [NSMutableArray array];
    NSMutableArray *next = [NSMutableArray array];
    for (UIViewController *controller in incoming) {
        AxsCallRecorderRecordingTabEntry *entry = AxsCallRecorderRecordingEntry(state.axs_callrecorder_entries, controller);
        UIViewController *original = entry ? entry.axs_callrecorder_original : controller;
        AxsCallRecorderRecordingTabRole role = entry ? entry.axs_callrecorder_role : AxsCallRecorderRecordingRole(original, 0);
        // Never resurrect a tab removed by PhoneTabs; a disabled, currently installed replacement is removed too.
        if (role && AxsCallRecorderRecordingTabDisabled(role)) continue;
        if (!AxsCallRecorderRecordingShouldReplace(role)) {
            [tabs addObject:original];
            continue;
        }
        if (!entry) {
            entry = [AxsCallRecorderRecordingTabEntry new];
            entry.axs_callrecorder_original = original;
            entry.axs_callrecorder_role = role;
            AxsCallRecorderRecordingListViewController *list = [AxsCallRecorderRecordingListViewController new];
            list.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
            AxsCallRecorderRecordingNavigationController *navigation =
                [[AxsCallRecorderRecordingNavigationController alloc] initWithRootViewController:list];
            [list loadViewIfNeeded]; // Starts the initial index load even before the first tab appearance.
            navigation.navigationBar.prefersLargeTitles = NO;
            // Root cannot pop. Native voicemail callbacks still own ONLY the detached native nav.
            navigation.interactivePopGestureRecognizer.enabled = NO;
            UITabBarItem *item = [[UITabBarItem alloc] initWithTitle:@"录音"
                image:[UIImage systemImageNamed:@"waveform"] tag:original.tabBarItem.tag];
            item.accessibilityIdentifier = role == AxsCallRecorderRecordingTabFavorites
                ? @"axs.callrecorder.recordings.favorites" : @"axs.callrecorder.recordings.voicemail";
            navigation.tabBarItem = item;
            entry.axs_callrecorder_replacement = navigation;
        }
        if (![next containsObject:entry]) [next addObject:entry];
        if (![tabs containsObject:entry.axs_callrecorder_replacement]) [tabs addObject:entry.axs_callrecorder_replacement];
    }
    for (AxsCallRecorderRecordingTabEntry *entry in state.axs_callrecorder_entries)
        if (![next containsObject:entry]) AxsCallRecorderRetireRecordingEntry(entry);
    state.axs_callrecorder_entries = next;
    return [tabs isEqualToArray:incoming] ? incoming : (incoming ? tabs : nil);
}
static void AxsCallRecorderSelectRecordingController(UITabBarController *owner, UIViewController *controller) {
    SEL selector = @selector(setSelectedViewController:);
    IMP implementation = class_getMethodImplementation(UITabBarController.class, selector);
    ((void (*)(id, SEL, UIViewController *))implementation)(owner, selector, controller);
}

static void AxsCallRecorderSetRecordingTabs(UITabBarController *owner, NSArray<UIViewController *> *incoming,
                                           void (^apply)(NSArray<UIViewController *> *)) {
    if (!NSThread.isMainThread) { apply(incoming); return; }
    [AxsCallRecorderRecordingTabOwners addObject:owner];
    AxsCallRecorderRecordingTabState *state = AxsCallRecorderRecordingState(owner);
    if (!state) { apply(incoming); return; }
    if (state.axs_callrecorder_applying) {
        // UIKit may forward the filtered array to its other setter; Phone may instead rebuild a native array.
        // Normalize BOTH cases. Reentrancy suppresses nested repair, never identity filtering.
        apply(AxsCallRecorderRecordingTabs(owner, incoming, state));
        return;
    }
    NSArray *before = state.axs_callrecorder_entries;
    UIViewController *selected = owner.selectedViewController;
    state.axs_callrecorder_pendingSelection = nil;
    state.axs_callrecorder_applying = YES;
    @try {
        NSArray *tabs = AxsCallRecorderRecordingTabs(owner, incoming, state);
        AxsCallRecorderUpdateRecordingDelegate(owner, state);
        apply(tabs);
        // A Phone override can call super with a cached native array, bypassing our entry setter hooks.
        // Verify once, then repair through the public UIKit base implementation, NOT the Phone override.
        NSArray *actual = owner.viewControllers;
        NSArray *checked = AxsCallRecorderRecordingTabs(owner, actual, state);
        if (![actual isEqualToArray:checked]) {
            SEL selector = @selector(setViewControllers:animated:);
            IMP implementation = class_getMethodImplementation(UITabBarController.class, selector);
            ((void (*)(id, SEL, NSArray *, BOOL))implementation)(owner, selector, checked, NO);
        }
        AxsCallRecorderUpdateRecordingDelegate(owner, state);
        UIViewController *intent = state.axs_callrecorder_pendingSelection ?: selected ?: owner.selectedViewController;
        UIViewController *resolved = AxsCallRecorderRecordingResolve(intent, before, state.axs_callrecorder_entries);
        if (resolved && [owner.viewControllers containsObject:resolved] && owner.selectedViewController != resolved)
            owner.selectedViewController = resolved;
        else if (owner.viewControllers.count && ![owner.viewControllers containsObject:owner.selectedViewController])
            owner.selectedViewController = owner.viewControllers.firstObject;
    } @finally {
        state.axs_callrecorder_pendingSelection = nil;
        state.axs_callrecorder_applying = NO;
    }
}
static void AxsCallRecorderRefreshRecordingTabs(UITabBarController *owner) {
    if (!NSThread.isMainThread) return;
    [AxsCallRecorderRecordingTabOwners addObject:owner];
    AxsCallRecorderRecordingTabState *state = AxsCallRecorderRecordingState(owner);
    if (!state || state.axs_callrecorder_applying) return; // Default OFF: do not even reset the native array.
    AxsCallRecorderSetRecordingTabs(owner, owner.viewControllers, ^(NSArray<UIViewController *> *tabs) {
        if (![owner.viewControllers isEqualToArray:tabs]) [owner setViewControllers:tabs animated:NO];
    });
}

%group AxsCallRecorderRecordingPhoneTabs
%hook PhoneTabBarController
// Matched iOS 16.6.1 Phone: currentTabViewType -> tabTypeForViewController:
// compares controller identity and asserts on our replacement nav (Evidence/Phone-crash-analysis.md).
// Preserve native classification/Handoff by translating only this owner's replacement object.
- (int)tabTypeForViewController:(UIViewController *)controller {
    if (NSThread.isMainThread) {
        AxsCallRecorderRecordingTabState *state = objc_getAssociatedObject(self, &AxsCallRecorderRecordingTabStateKey);
        AxsCallRecorderRecordingTabEntry *entry = AxsCallRecorderRecordingEntry(state.axs_callrecorder_entries, controller);
        if (entry && controller == entry.axs_callrecorder_replacement && entry.axs_callrecorder_original)
            return %orig(entry.axs_callrecorder_original);
    }
    return %orig(controller); // Native, nil, foreign-owner, retired and unknown inputs are unchanged.
}
- (void)setDelegate:(id<UITabBarControllerDelegate>)delegate {
    AxsCallRecorderRecordingTabState *state = objc_getAssociatedObject(self, &AxsCallRecorderRecordingTabStateKey);
    AxsCallRecorderRecordingTabDelegate *proxy = state.axs_callrecorder_delegate;
    if (NSThread.isMainThread && state.axs_callrecorder_entries.count && proxy && delegate != proxy) {
        proxy.axs_callrecorder_original = delegate;
        %orig(proxy);
        return;
    }
    %orig(delegate);
}
- (void)setViewControllers:(NSArray<UIViewController *> *)controllers {
    AxsCallRecorderSetRecordingTabs(self, controllers, ^(NSArray<UIViewController *> *tabs) { %orig(tabs); });
}
- (void)setViewControllers:(NSArray<UIViewController *> *)controllers animated:(BOOL)animated {
    AxsCallRecorderSetRecordingTabs(self, controllers, ^(NSArray<UIViewController *> *tabs) { %orig(tabs, animated); });
}
- (void)setSelectedViewController:(UIViewController *)controller {
    AxsCallRecorderRecordingTabState *state = objc_getAssociatedObject(self, &AxsCallRecorderRecordingTabStateKey);
    if (NSThread.isMainThread && state) {
        AxsCallRecorderRecordingTabEntry *entry = AxsCallRecorderRecordingEntry(state.axs_callrecorder_entries, controller);
        if (entry) {
            UIViewController *replacement = entry.axs_callrecorder_replacement;
            if ([self.viewControllers containsObject:replacement])
                AxsCallRecorderSelectRecordingController(self, replacement);
            else if (state.axs_callrecorder_applying)
                state.axs_callrecorder_pendingSelection = replacement;
            return; // Phone's setter only accepts its own native tab controllers.
        }
        if (controller && ![self.viewControllers containsObject:controller] &&
            AxsCallRecorderRecordingTabDisabled(AxsCallRecorderRecordingRole(controller, 0))) return;
    }
    %orig(controller);
}
- (void)viewWillAppear:(BOOL)animated {
    AxsCallRecorderRefreshRecordingTabs(self);
    %orig(animated);
    // A native appearance implementation may have rebuilt its tabs through UIKit.
    AxsCallRecorderRefreshRecordingTabs(self);
}
%end
%end

static void AxsCallRecorderInstallRecordingTabHooks(void) {
    if (AxsCallRecorderRecordingTabHooksInstalled || !NSThread.isMainThread) return;
    Class target = NSClassFromString(@"PhoneTabBarController");
    if (!target || ![target isSubclassOfClass:UITabBarController.class]) return;
    // The only private hook is evidence-backed int(self, SEL, object), not NSInteger.
    // Fail closed BEFORE installing replacement hooks if another Phone build changes this ABI.
    Method identity = class_getInstanceMethod(target, NSSelectorFromString(@"tabTypeForViewController:"));
    if (!identity || method_getNumberOfArguments(identity) != 3) return;
    char *resultType = method_copyReturnType(identity);
    char *controllerType = method_copyArgumentType(identity, 2);
    BOOL identityABI = resultType && controllerType &&
        strcmp(resultType, "i") == 0 && strcmp(controllerType, "@") == 0;
    free(resultType);
    free(controllerType);
    if (!identityABI) return;
    %init(AxsCallRecorderRecordingPhoneTabs);
    AxsCallRecorderRecordingTabHooksInstalled = YES;
}
static void AxsCallRecorderDiscoverRecordingTabs(UIViewController *controller, NSUInteger depth) {
    if (!controller || depth > 12) return;
    Class target = NSClassFromString(@"PhoneTabBarController");
    if (target && [controller isKindOfClass:target]) {
        AxsCallRecorderRefreshRecordingTabs((UITabBarController *)controller);
        return;
    }
    for (UIViewController *child in controller.childViewControllers)
        AxsCallRecorderDiscoverRecordingTabs(child, depth + 1);
    AxsCallRecorderDiscoverRecordingTabs(controller.presentedViewController, depth + 1);
}
static void AxsCallRecorderRefreshKnownRecordingTabs(void) {
    AxsCallRecorderInstallRecordingTabHooks();
    if (!AxsCallRecorderRecordingTabHooksInstalled) return;
    for (UITabBarController *owner in AxsCallRecorderRecordingTabOwners.allObjects)
        AxsCallRecorderRefreshRecordingTabs(owner); // Includes off-screen tabs: restoration never requires view.window.
    if (!AxsCallRecorderRecordingShouldReplace(AxsCallRecorderRecordingTabFavorites) &&
        !AxsCallRecorderRecordingShouldReplace(AxsCallRecorderRecordingTabVoicemail)) return;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows)
            AxsCallRecorderDiscoverRecordingTabs(window.rootViewController, 0);
    }
}
%ctor {
    @autoreleasepool {
        axs_callrecorder_installRecordingAccess();
        if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobilephone"]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            AxsCallRecorderRecordingTabOwners = [NSHashTable weakObjectsHashTable];
            AxsCallRecorderRecordingObservers = [NSMutableArray array];
            for (NSString *name in @[NSBundleDidLoadNotification, UIApplicationDidFinishLaunchingNotification,
                                     UIApplicationDidBecomeActiveNotification, AxsCallRecorderRecordingsChanged]) {
                id observer = [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) { AxsCallRecorderRefreshKnownRecordingTabs(); }];
                [AxsCallRecorderRecordingObservers addObject:observer];
            }
            AxsCallRecorderRefreshKnownRecordingTabs();
        });
    }
}

