#import "ChatController_Private.h"
#import "TBSession.h"
#import <Security/Security.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <unistd.h>

/* Administrator (sudo) mode for Commander. The person turns it on here and types the administrator password
   once; it is kept in the Keychain, readable only by this app. Commander runs as a separate program, which cannot
   open that Keychain without asking, so when a command needs sudo it asks this app for the password over a socket only this
   account can use. The model never sees it. */

static NSString *kSudoService = @"Tiger Build Commander administrator";

static NSString *runCommander(NSString *flag)
{
    NSTask *task = [[[NSTask alloc] init] autorelease];
    NSPipe *pipe = [NSPipe pipe];
    NSData *data;
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:TBCommanderProgram()])
        return nil;
    [task setLaunchPath:TBCommanderProgram()];
    [task setArguments:[NSArray arrayWithObjects:@"--sudo", flag, nil]];
    [task setStandardOutput:pipe];
    [task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
    [task launch];
    data = [[pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
}

/* Whether the item exists, asked by its attributes only: the password is not opened, so the Keychain does not ask and nothing waits on its question
   (opening Preferences used to freeze while the question from launch was still on the screen). The password is opened only at launch and when a command needs it. */
static BOOL passwordSaved(void)
{
    const char *service = [kSudoService UTF8String];
    const char *account = [NSUserName() UTF8String];
    SecKeychainAttribute attributes[2];
    SecKeychainAttributeList list;
    SecKeychainSearchRef search = NULL;
    SecKeychainItemRef item = NULL;
    BOOL found = NO;
    attributes[0].tag = kSecServiceItemAttr;
    attributes[0].length = (UInt32)strlen(service);
    attributes[0].data = (void *)service;
    attributes[1].tag = kSecAccountItemAttr;
    attributes[1].length = (UInt32)strlen(account);
    attributes[1].data = (void *)account;
    list.count = 2;
    list.attr = attributes;
    if (SecKeychainSearchCreateFromAttributes(NULL, kSecGenericPasswordItemClass, &list, &search) == noErr && search) {
        found = SecKeychainSearchCopyNext(search, &item) == noErr;
        CFRelease(search);
    }
    if (item)
        CFRelease(item);
    return found;
}

static void forgetPassword(void)
{
    const char *service = [kSudoService UTF8String];
    const char *account = [NSUserName() UTF8String];
    SecKeychainItemRef item = NULL;
    if (SecKeychainFindGenericPassword(NULL, strlen(service), service, strlen(account), account, NULL, NULL, &item) == noErr && item) {
        SecKeychainItemDelete(item);
        CFRelease(item);
    }
}

static BOOL savePassword(NSString *password)
{
    const char *service = [kSudoService UTF8String];
    const char *account = [NSUserName() UTF8String];
    const char *secret = [password UTF8String];
    forgetPassword();
    return SecKeychainAddGenericPassword(NULL, strlen(service), service, strlen(account), account, strlen(secret), secret, NULL) == noErr;
}

/* ---- handing the password to Commander ---- */

/* The same path Commander uses (the sudo socket in CMProcess.m). */
static NSString *brokerPath(void)
{
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Tiger Build/commander/sudo.sock"];
    if ([path length] > 100)
        path = [NSString stringWithFormat:@"/tmp/tigerbuild-%d-sudo.sock", (int)getuid()];
    return path;
}

/* The key another computer's Tiger Build sends with a sudo request (Preferences, Commander Options), kept in the Keychain, never on disk. */
static NSString *kRemoteKeyService = @"Tiger Build Commander remote sudo key";

static NSString *remoteSudoKey(BOOL create)
{
    const char *service = [kRemoteKeyService UTF8String];
    const char *account = [NSUserName() UTF8String];
    UInt32 length = 0;
    void *data = NULL;
    NSString *key = nil;
    if (SecKeychainFindGenericPassword(NULL, strlen(service), service, strlen(account), account, &length, &data, NULL) == noErr) {
        key = [[[NSString alloc] initWithBytes:data length:length encoding:NSUTF8StringEncoding] autorelease];
        SecKeychainItemFreeContent(NULL, data);
    } else if (create) {
        const char *secret;
        key = [NSString stringWithFormat:@"%08x%08x%08x%08x", arc4random(), arc4random(), arc4random(), arc4random()];
        secret = [key UTF8String];
        if (SecKeychainAddGenericPassword(NULL, strlen(service), service, strlen(account), account, strlen(secret), secret, NULL) != noErr)
            key = nil;
    }
    return key;
}

/* Whether the computer's request may have the password: a key of a Commander this app started for a chat with sudo ticked, or this
   Mac's remote key when the person allows other computers to use sudo here. Anything else on this account gets nothing. */
static BOOL keyAccepted(NSString *key)
{
    if (TBSudoLocalKeyKnown(key))
        return YES;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"TBRemoteSudo"] && TBCommanderRemoteAllowed()) {
        NSString *remote = remoteSudoKey(NO);
        return [remote length] && [remote isEqualToString:key];
    }
    return NO;
}

/* "screenshot FILE": the picture is taken here, in the login session this app runs in. A program started over SSH on 10.5 and later has no window server
   and gets a black picture. FILE must be a new name in a folder only this account can use. */
static void answerScreenshot(int client, const char *file)
{
    NSString *path = [NSString stringWithUTF8String:file];
    NSString *folder = [path stringByDeletingLastPathComponent];
    struct stat st;
    const char *bad = NULL;
    if (![path hasPrefix:@"/"] || [path rangeOfString:@".."].length)
        bad = "not a plain path";
    else if (lstat([folder fileSystemRepresentation], &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != getuid() || (st.st_mode & 077))
        bad = "the folder is not private to this account";
    else if (lstat([path fileSystemRepresentation], &st) == 0)
        bad = "the file exists";
    if (!bad) {
        /* With the display asleep screencapture succeeds and writes nothing: wake it (as a keystroke would) and try again */
        int attempt;
        for (attempt = 0; attempt < 3 && !bad; attempt++) {
            NSTask *task = [[[NSTask alloc] init] autorelease];
            if (attempt) {
                UpdateSystemActivity(1);   /* UsrActivity */
                sleep(2);
            }
            [task setLaunchPath:@"/usr/sbin/screencapture"];
            [task setArguments:[NSArray arrayWithObjects:@"-x", path, nil]];
            [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]];
            [task setStandardOutput:[NSFileHandle fileHandleWithNullDevice]];
            [task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
            NS_DURING
                [task launch];
                [task waitUntilExit];
                if ([task terminationStatus] != 0)
                    bad = "screencapture failed";
            NS_HANDLER
                bad = "screencapture would not start";
            NS_ENDHANDLER
            if (!bad && lstat([path fileSystemRepresentation], &st) == 0 && st.st_size > 0)
                break;
            if (attempt == 2 && !bad)
                bad = "the display is asleep or off";
        }
    }
    if (bad) {
        char line[160];
        snprintf(line, sizeof line, "error: %s\n", bad);
        write(client, line, strlen(line));
    } else
        write(client, "ok\n", 3);
}

static void answerCommander(int client)
{
    char request[512];
    ssize_t got = read(client, request, sizeof(request) - 1);
    const char *service = [kSudoService UTF8String];
    const char *account = [NSUserName() UTF8String];
    UInt32 length = 0;
    void *data = NULL;
    uid_t uid;
    gid_t gid;
    if (got <= 0 || getpeereid(client, &uid, &gid) != 0 || uid != getuid())
        return;
    request[got] = 0;
    if (strncmp(request, "screenshot ", 11) == 0 && request[got - 1] == '\n') {
        request[got - 1] = 0;
        answerScreenshot(client, request + 11);
        return;
    }
    if (strncmp(request, "password ", 9) != 0 || request[got - 1] != '\n')
        return;
    request[got - 1] = 0;
    if (!keyAccepted([NSString stringWithUTF8String:request + 9])) {
        const char *refused = "error: administrator mode is not switched on for this chat.\n";
        write(client, refused, strlen(refused));
        return;
    }
    if (SecKeychainFindGenericPassword(NULL, strlen(service), service, strlen(account), account, &length, &data, NULL) == noErr) {
        write(client, data, length);
        write(client, "\n", 1);
        memset(data, 0, length);
        SecKeychainItemFreeContent(NULL, data);
    } else {
        const char *none = "error: no administrator password is saved. A person can set it in Tiger Build: Preferences, Commander.\n";
        write(client, none, strlen(none));
    }
}

/* Whether sudo takes this password for this account. */
static BOOL passwordAccepted(NSString *password)
{
    NSTask *forget = [[[NSTask alloc] init] autorelease];
    NSTask *check = [[[NSTask alloc] init] autorelease];
    NSPipe *input = [NSPipe pipe];
    [forget setLaunchPath:@"/usr/bin/sudo"];
    [forget setArguments:[NSArray arrayWithObject:@"-k"]];
    [forget launch];
    [forget waitUntilExit];
    [check setLaunchPath:@"/usr/bin/sudo"];
    [check setArguments:[NSArray arrayWithObjects:@"-S", @"-v", @"-p", @"", nil]];
    [check setStandardInput:input];
    [check setStandardOutput:[NSFileHandle fileHandleWithNullDevice]];
    [check setStandardError:[NSFileHandle fileHandleWithNullDevice]];
    [check launch];
    [[input fileHandleForWriting] writeData:[[password stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [[input fileHandleForWriting] closeFile];
    [check waitUntilExit];
    return [check terminationStatus] == 0;
}

@implementation ChatController (Sudo)

/* At launch, with administrator mode on, the saved password is read once and let go. The Keychain asks the first time a new build of this program goes near
   the item; asking now means the question comes at the start and is answered once, not later in the middle of a command (or when Preferences opens). */
- (void)sudoLaunchCheck:(id)unused
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *reply = getenv("TB_NO_KEYCHAIN") ? nil : runCommander(@"status");   /* TB_NO_KEYCHAIN: a test run, which keeps away from the Keychain */
    (void)unused;
    if (reply && [reply hasPrefix:@"on"]) {
        const char *service = [kSudoService UTF8String];
        const char *account = [NSUserName() UTF8String];
        UInt32 length = 0;
        void *data = NULL;
        if (SecKeychainFindGenericPassword(NULL, strlen(service), service, strlen(account), account, &length, &data, NULL) == noErr && data) {
            memset(data, 0, length);
            SecKeychainItemFreeContent(NULL, data);
        }
    }
    [pool release];
}

- (void)checkSudoAtLaunch
{
    [NSThread detachNewThreadSelector:@selector(sudoLaunchCheck:) toTarget:self withObject:nil];
}

- (BOOL)administratorPasswordSaved
{
    return passwordSaved();
}

- (void)sudoBrokerLoop:(NSNumber *)listener
{
    int fd = [listener intValue];
    for (;;) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        int client = accept(fd, NULL, NULL);
        if (client >= 0) {
            struct timeval wait;
            wait.tv_sec = 5;
            wait.tv_usec = 0;
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof(wait));
            answerCommander(client);
            close(client);
        }
        [pool release];
    }
}

/* Called once at launch. */
- (void)startSudoBroker
{
    static BOOL started = NO;
    NSString *path = brokerPath();
    struct sockaddr_un address;
    int fd;
    if (started)
        return;
    started = YES;
    {
        NSString *folder = [path stringByDeletingLastPathComponent];
        NSDictionary *private = [NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions];
        [[NSFileManager defaultManager] createDirectoryAtPath:[folder stringByDeletingLastPathComponent] attributes:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:folder attributes:private];
    }
    unlink([path fileSystemRepresentation]);
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strlcpy(address.sun_path, [path fileSystemRepresentation], sizeof(address.sun_path));
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 4) != 0) {
        close(fd);
        return;
    }
    chmod([path fileSystemRepresentation], 0600);
    [NSThread detachNewThreadSelector:@selector(sudoBrokerLoop:) toTarget:self withObject:[NSNumber numberWithInt:fd]];
}

- (void)sudoPanelOK:(id)sender
{
    (void)sender;
    [NSApp stopModalWithCode:1];
}

- (void)sudoPanelCancel:(id)sender
{
    (void)sender;
    [NSApp stopModalWithCode:0];
}

/* nil when the person cancels. */
- (NSString *)askAdministratorPassword
{
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 400, 196) styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:NO];
    NSTextField *label = [[[NSTextField alloc] initWithFrame:NSMakeRect(20, 146, 360, 34)] autorelease];
    NSSecureTextField *field = [[[NSSecureTextField alloc] initWithFrame:NSMakeRect(20, 114, 360, 22)] autorelease];
    NSTextField *note = [[[NSTextField alloc] initWithFrame:NSMakeRect(20, 54, 360, 52)] autorelease];
    NSButton *ok = [[[NSButton alloc] initWithFrame:NSMakeRect(300, 12, 80, 28)] autorelease];
    NSButton *cancel = [[[NSButton alloc] initWithFrame:NSMakeRect(210, 12, 80, 28)] autorelease];
    NSString *password = nil;
    int result;
    [panel setTitle:@"Administrator Password"];
    [label setStringValue:[NSString stringWithFormat:@"Password for %@ on this Mac, so agents can run commands with sudo:", NSFullUserName()]];
    [note setStringValue:@"It is kept in your Keychain, used only when a command needs sudo, and handed to Commander only while Tiger Build is open. The model never sees it."];
    [label setFont:[NSFont systemFontOfSize:12]];
    [note setFont:[NSFont systemFontOfSize:11]];
    TBStyleAsLabel(label);
    TBStyleAsLabel(note);
    [ok setTitle:@"OK"];
    [ok setBezelStyle:NSRoundedBezelStyle];
    [ok setKeyEquivalent:@"\r"];
    [ok setTarget:self];
    [ok setAction:@selector(sudoPanelOK:)];
    [cancel setTitle:@"Cancel"];
    [cancel setBezelStyle:NSRoundedBezelStyle];
    [cancel setKeyEquivalent:@"\033"];
    [cancel setTarget:self];
    [cancel setAction:@selector(sudoPanelCancel:)];
    [[panel contentView] addSubview:label];
    [[panel contentView] addSubview:field];
    [[panel contentView] addSubview:note];
    [[panel contentView] addSubview:ok];
    [[panel contentView] addSubview:cancel];
    [panel setInitialFirstResponder:field];
    [panel center];
    [panel setLevel:NSFloatingWindowLevel];
    result = [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
    if (result == 1)
        password = [NSString stringWithString:[field stringValue]];
    [field setStringValue:@""];
    [panel release];
    return password;
}

/* Asks until sudo accepts the password, then keeps it. NO if the person gives up. */
- (BOOL)saveAdministratorPassword
{
    for (;;) {
        NSString *password = [self askAdministratorPassword];
        if (!password)
            return NO;
        if ([password length] == 0 || !passwordAccepted(password)) {
            NSRunAlertPanel(@"That password was not accepted",
                @"Use the password you log in to this Mac with. The account must be an administrator.", @"Try Again", nil, nil);
            continue;
        }
        if (!savePassword(password)) {
            NSRunAlertPanel(@"The password could not be saved", @"The Keychain refused it. Unlock the login keychain and try again.", @"OK", nil, nil);
            return NO;
        }
        return YES;
    }
}

- (void)refreshSudoStatus
{
    NSButton *check = [prefsFields objectForKey:@"sudo.check"];
    NSTextField *status = [prefsFields objectForKey:@"sudo.status"];
    NSString *reply = runCommander(@"status");
    BOOL on = reply && [reply hasPrefix:@"on"];
    BOOL saved = passwordSaved();
    if (!reply) {
        [check setEnabled:NO];
        [status setStringValue:@"Commander is not installed on this Mac yet."];
        return;
    }
    [check setEnabled:YES];
    [check setState:on ? NSOnState : NSOffState];
    if (on && saved)
        [status setStringValue:@"On. Agents can use sudo here while Tiger Build is open."];
    else if (on)
        [status setStringValue:@"On, but no password is saved. Choose Set Password."];
    else
        [status setStringValue:@"Off. Agents cannot use sudo on this Mac."];
}

- (IBAction)toggleSudoMode:(id)sender
{
    if ([sender state] == NSOnState) {
        NSString *reply;
        if (!passwordSaved() && ![self saveAdministratorPassword]) {
            [self refreshSudoStatus];
            return;
        }
        reply = runCommander(@"on");
        if (!reply || ![reply hasPrefix:@"on"])
            NSRunAlertPanel(@"Administrator mode is still off", @"A policy file on this Mac (/etc/ppc-commander.json) keeps it off.", @"OK", nil, nil);
    } else {
        runCommander(@"off");
        forgetPassword();
    }
    [self refreshSudoStatus];
}

/* Other computers may run sudo here (needs Allow Other Computers): the setting, and Commander's own copy of it. */
- (void)setRemoteSudo:(BOOL)on
{
    if (on) {
        remoteSudoKey(YES);
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"TBRemoteSudo"];
        runCommander(@"remote-on");
    } else {
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"TBRemoteSudo"];
        runCommander(@"remote-off");
    }
}

/* the key of this Mac's remote sudo, when other computers may use it; nil otherwise (never made here) */
- (NSString *)remoteSudoKeyIfAllowed
{
    return [self remoteSudoOn] ? remoteSudoKey(NO) : nil;
}

- (BOOL)remoteSudoOn
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"TBRemoteSudo"];
}

- (BOOL)administratorPasswordIsSaved
{
    return passwordSaved();
}

/* The key goes on the pasteboard, to be pasted into the server's settings on the other computer. */
- (void)copyRemoteSudoKey:(id)sender
{
    NSString *key = remoteSudoKey(YES);
    (void)sender;
    if (!key)
        return;
    [[NSPasteboard generalPasteboard] declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [[NSPasteboard generalPasteboard] setString:key forType:NSStringPboardType];
    NSRunAlertPanel(@"Key copied", @"The key is %@\n\nAnother Tiger Build: add a line TB_SUDO_KEY=%@ to the Environment box of the server's settings (Tool Settings, MCP Servers, Edit); that chat needs its Administrator (sudo) item ticked.\n\n"
        @"Claude Desktop, Claude Code and other MCP programs: give ssh the option -o SendEnv=TB_SUDO_KEY and put TB_SUDO_KEY=%@ in the program's environment for that server (an \"env\" entry in Claude Desktop's config, -e in claude mcp add). The Screen tab's copy buttons do this for you while remote sudo is on.", @"OK", nil, nil, key, key, key);
}

- (IBAction)setAdministratorPassword:(id)sender
{
    (void)sender;
    [self saveAdministratorPassword];
    [self refreshSudoStatus];
}

@end
