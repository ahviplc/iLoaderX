// Signs SideStore or AltStore in with the Apple ID that installed it.
//
// iLoader X and siboot X add this library to the store they install, as the
// last library its binary loads (weakly: without it the store opens as ever),
// and leave a note in the store's own container, in Library/Preferences, which
// no other app can see and the Files app doesn't show. (Inside LiveContainer
// SideStore's Library is in LiveContainer's Documents, which Files does show:
// there the note is in sight until the store is opened.) The first time the
// store opens, this library
//
//   1. puts what the note holds into the store's Keychain, under the names the
//      store itself uses, and takes those secrets out of the note;
//   2. once the store has opened its database, marks the account and the team
//      as the active ones, through the store's own Core Data stack;
//   3. deletes the note.
//
// From then on it finds no note and does nothing. It never talks to the
// network, never logs a value, and leaves alone a store that is signed in with
// another Apple ID.
//
// On the way it keeps the store from signing itself out again: both stores do
// at their first launch, and SideStore 0.7.0 twice more in the clean-up it runs
// once after an update, whose sixth pass also drops the client info the
// sign-in was made with. What can be is passed over, and for half a minute a
// sign-in that goes all the same is put back.
//
// A store that isn't given a sign-in has that same clean-up at its first
// launch, which would leave it with a client info and no serial number that
// Apple refuses. Its note says `keeps` and holds no account: the library only
// puts back those settings, and the store asks for the Apple ID as ever.
//
// The note is a property list:
//
//   format    1
//   until     Date after which it's thrown away unread
//   services  [String]            the Keychain services the store may use
//   keychain  {name: String|Data} only the names in `allowedItems`
//   defaults  {name: Bool|Int}    only the names in `allowedDefaults`
//   keeps     true for a note with no more than `format` and `until`
//   account   {identifier, appleID, firstName, lastName}
//   team      {identifier, name, type}   type as the stores number it:
//                                        1 free, 2 individual, 3 organization
//
// Built by build.sh into an arm64 library for iOS 15 and later.

#import "SignInCourier.h"
#import <CoreData/CoreData.h>
#import <Security/Security.h>

static NSString *const kNote = @"Library/Preferences/signin-courier.plist";
static NSString *const kEmail = @"appleIDEmailAddress";

static NSArray<NSString *> *allowedItems(void) {
    return @[ kEmail, @"appleIDPassword", @"appleIDAdsid", @"appleIDXcodeToken", @"signingCertificate",
              @"signingCertificatePassword", @"identifier", @"adiPb", @"deviceUDID" ];
}

static NSArray<NSString *> *allowedDefaults(void) {
    return @[ @"isDeviceRegistered", @"activeAppsLimit" ];
}

static id typed(NSDictionary *from, NSString *key, Class kind) {
    id value = [from isKindOfClass:NSDictionary.class] ? from[key] : nil;
    return [value isKindOfClass:kind] ? value : nil;
}

static NSData *bytes(id value) {
    if ([value isKindOfClass:NSData.class]) return value;
    if ([value isKindOfClass:NSString.class]) return [value dataUsingEncoding:NSUTF8StringEncoding];
    return nil;
}

static NSString *text(NSDictionary *from, NSString *key) {
    return typed(from, key, NSString.class) ?: @"";
}

static void removeNote(NSString *path) {
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}

// MARK: What signs the store out as it starts

/// SideStore's `MaintenanceManager`: passes 1 and 2 only empty the Keychain
/// and sign out, the later ones move files.
static NSString *const kPasses = @"SideStore.maintenanceCounter";
static const NSInteger kPassesThatSignOut = 2;

static void passOverSignOuts(NSUserDefaults *defaults, NSArray *services) {
    if (![defaults objectForKey:@"firstLaunch"]) [defaults setObject:[NSDate date] forKey:@"firstLaunch"];
    if (![services containsObject:@"com.SideStore.SideStore"]) return;
    NSNumber *done = [defaults objectForKey:kPasses];
    if (![done isKindOfClass:NSNumber.class] || done.integerValue < kPassesThatSignOut) {
        [defaults setObject:@(kPassesThatSignOut) forKey:kPasses];
    }
}

/// Puts back the client info and the serial number set as the store was
/// installed, if it drops them while it starts, as pass 6 does; the defaults it
/// falls back to are ones Apple refuses. `then` is called once it has started.
static void keepAnisetteSettings(NSUserDefaults *defaults, void (^then)(void)) {
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    for (NSString *name in @[ @"customAnisetteClientInfo", @"customAnisetteUserAgent",
                              @"customAnisetteSerialNumber" ]) {
        id value = [defaults objectForKey:name];
        if ([value isKindOfClass:NSString.class]) kept[name] = value;
    }
    if (kept.count == 0) return then();
    void (^putBack)(void) = ^{
        for (NSString *name in kept) {
            if (![defaults objectForKey:name]) [defaults setObject:kept[name] forKey:name];
        }
    };
    // Named in full, not linked: where it's exported from changed between iOS versions.
    id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:@"NSUserDefaultsDidChangeNotification" object:nil queue:nil
                usingBlock:^(NSNotification *change) { putBack(); }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        putBack();
        then();
    });
}

// MARK: Database

static NSManagedObject *first(NSManagedObjectContext *context, NSString *entity, NSPredicate *predicate) {
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:entity];
    request.predicate = predicate;
    request.fetchLimit = 1;
    return [context executeFetchRequest:request error:nil].firstObject;
}

static BOOL has(NSEntityDescription *entity, NSArray<NSString *> *attributes) {
    NSDictionary *known = entity.attributesByName;
    for (NSString *name in attributes) {
        if (!known[name]) return NO;
    }
    return entity != nil;
}

/// A database with the tables both stores have had since AltStore 1.0.
static BOOL isStoreDatabase(NSPersistentStoreCoordinator *coordinator) {
    NSDictionary *entities = coordinator.managedObjectModel.entitiesByName;
    return has(entities[@"Account"], @[ @"appleID", @"firstName", @"lastName", @"identifier", @"isActiveAccount" ])
        && has(entities[@"Team"], @[ @"identifier", @"name", @"type", @"isActiveTeam" ])
        && [entities[@"Team"] relationshipsByName][@"account"] != nil;
}

static BOOL activate(NSManagedObjectContext *context, NSDictionary *account, NSDictionary *team) {
    NSString *teamID = text(team, @"identifier"), *appleID = text(account, @"appleID");
    NSManagedObject *t = first(context, @"Team", [NSPredicate predicateWithFormat:@"identifier == %@", teamID]);
    NSManagedObject *a = [t valueForKey:@"account"];
    if (!a) a = first(context, @"Account", [NSPredicate predicateWithFormat:@"identifier == %@ OR appleID ==[c] %@",
                                            text(account, @"identifier"), appleID]);
    if (!a) {
        a = [NSEntityDescription insertNewObjectForEntityForName:@"Account" inManagedObjectContext:context];
        [a setValue:text(account, @"identifier") forKey:@"identifier"];
        [a setValue:text(account, @"firstName") forKey:@"firstName"];
        [a setValue:text(account, @"lastName") forKey:@"lastName"];
    }
    [a setValue:appleID forKey:@"appleID"];
    if (!t) {
        t = [NSEntityDescription insertNewObjectForEntityForName:@"Team" inManagedObjectContext:context];
        [t setValue:teamID forKey:@"identifier"];
    }
    [t setValue:text(team, @"name") forKey:@"name"];
    [t setValue:typed(team, @"type", NSNumber.class) ?: @0 forKey:@"type"];
    if (![t valueForKey:@"account"]) [t setValue:a forKey:@"account"];

    // One of each is active.
    for (NSManagedObject *other in [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Account"]
                                                          error:nil]) {
        [other setValue:@(other == a) forKey:@"isActiveAccount"];
    }
    for (NSManagedObject *other in [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Team"]
                                                          error:nil]) {
        [other setValue:@(other == t) forKey:@"isActiveTeam"];
    }
    NSError *error = nil;
    if ([context save:&error]) return YES;
    NSLog(@"[SignInCourier] The store's database refused the account (%@ %ld).", error.domain, (long)error.code);
    return NO;
}

/// The store's database, once the account is active in it.
static __weak NSPersistentStoreCoordinator *theDatabase;

/// `activate` on a queue of its own; `then` is told how it went.
static void activateIn(NSPersistentStoreCoordinator *coordinator, NSDictionary *account, NSDictionary *team,
                       void (^then)(BOOL saved)) {
    NSManagedObjectContext *context =
        [[NSManagedObjectContext alloc] initWithConcurrencyType:NSPrivateQueueConcurrencyType];
    context.persistentStoreCoordinator = coordinator;
    context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy;
    [context performBlock:^{
        BOOL saved = NO;
        @try {
            saved = activate(context, account, team);
        } @catch (NSException *exception) {
            NSLog(@"[SignInCourier] The store's database isn't one this knows (%@).", exception.name);
        }
        then(saved);
    }];
}

/// Waits for the store to open its database, then marks the account and team
/// active in it. A store updating an older database opens passing ones on the
/// way, so what has just been opened is looked at again a moment later.
static void activateWhenOpen(NSString *path, NSDictionary *account, NSDictionary *team) {
    __block BOOL done = NO;
    __block id observer = nil;
    observer = [NSNotificationCenter.defaultCenter
        addObserverForName:NSPersistentStoreCoordinatorStoresDidChangeNotification object:nil queue:nil
                usingBlock:^(NSNotification *note) {
        __weak NSPersistentStoreCoordinator *opened = note.object;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            NSPersistentStoreCoordinator *coordinator = opened;
            if (done || !coordinator || coordinator.persistentStores.count == 0 || !isStoreDatabase(coordinator)) return;
            done = YES;
            activateIn(coordinator, account, team, ^(BOOL saved) {
                removeNote(path);
                if (saved) NSLog(@"[SignInCourier] The store is signed in.");
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (saved) theDatabase = opened;
                    if (observer) [NSNotificationCenter.defaultCenter removeObserver:observer];
                    observer = nil;
                });
            });
        });
    }];
}

/// Looks every second, `seconds` times, whether the store has signed itself out
/// while it starts, and signs it in again.
static void watch(int seconds, BOOL (^isSignedOut)(void), void (^signInAgain)(void)) {
    if (seconds == 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (isSignedOut()) signInAgain();
        watch(seconds - 1, isSignedOut, signInAgain);
    });
}

// MARK: The note

/// NO when the Keychain refuses one.
static BOOL putItems(NSDictionary *items, NSArray *services, SICKeychainWrite write) {
    for (NSString *service in services) {
        if (![service isKindOfClass:NSString.class]) continue;
        for (NSString *name in allowedItems()) {
            NSData *value = bytes(items[name]);
            if (value && !write(service, name, value)) return NO;
        }
    }
    return YES;
}

BOOL SICDeliver(NSString *path, NSUserDefaults *defaults, SICKeychainRead read, SICKeychainWrite write) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return NO;
    NSDictionary *note = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    NSDate *until = typed(note, @"until", NSDate.class);
    NSDictionary *account = typed(note, @"account", NSDictionary.class);
    NSDictionary *team = typed(note, @"team", NSDictionary.class);
    BOOL known = [typed(note, @"format", NSNumber.class) isEqual:@1] && until && until.timeIntervalSinceNow >= 0;
    if (known && [typed(note, @"keeps", NSNumber.class) isEqual:@YES]) {
        // Until then it stays: a store closed before its clean-up has it at the next launch.
        keepAnisetteSettings(defaults, ^{ removeNote(path); });
        return YES;
    }
    if (!known
        || text(account, @"appleID").length == 0 || text(account, @"identifier").length == 0
        || text(team, @"identifier").length == 0) {
        NSLog(@"[SignInCourier] The note is out of date or not one this knows; thrown away.");
        removeNote(path);
        return NO;
    }

    NSDictionary *items = typed(note, @"keychain", NSDictionary.class);
    if (items) {
        NSArray *services = typed(note, @"services", NSArray.class);
        NSData *email = bytes(items[kEmail]);
        for (NSString *service in services) {
            NSData *theirs = [service isKindOfClass:NSString.class] ? read(service, kEmail) : nil;
            if (!theirs.length || !email) continue;
            NSString *now = [[NSString alloc] initWithData:theirs encoding:NSUTF8StringEncoding];
            NSString *ours = [[NSString alloc] initWithData:email encoding:NSUTF8StringEncoding];
            if (now && ours && [now caseInsensitiveCompare:ours] != NSOrderedSame) {
                NSLog(@"[SignInCourier] The store is signed in with another Apple ID; left as it is.");
                removeNote(path);
                return NO;
            }
        }
        if (!putItems(items, services, write)) {
            // Before the first unlock, say: the next launch tries again.
            NSLog(@"[SignInCourier] The Keychain refused an item; trying again at the next launch.");
            return NO;
        }
        watch(30, ^BOOL{
            for (NSString *service in services) {
                if ([service isKindOfClass:NSString.class] && !read(service, kEmail).length) return YES;
            }
            return NO;
        }, ^{
            NSLog(@"[SignInCourier] The store signed itself out as it started; signing it in again.");
            putItems(items, services, write);
            NSPersistentStoreCoordinator *coordinator = theDatabase;
            if (coordinator) activateIn(coordinator, account, team, ^(BOOL saved) {});
        });
        // The secrets leave the note before anything else can go wrong.
        NSMutableDictionary *rest = [note mutableCopy];
        [rest removeObjectForKey:@"keychain"];
        NSData *left = [NSPropertyListSerialization dataWithPropertyList:rest format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0 error:nil];
        if (![left writeToFile:path atomically:YES]) removeNote(path);
    }

    passOverSignOuts(defaults, typed(note, @"services", NSArray.class));
    keepAnisetteSettings(defaults, ^{});
    NSDictionary *settings = typed(note, @"defaults", NSDictionary.class);
    for (NSString *name in allowedDefaults()) {
        NSNumber *value = typed(settings, name, NSNumber.class);
        if (value && ![defaults objectForKey:name]) [defaults setObject:value forKey:name];
    }

    activateWhenOpen(path, account, team);
    return YES;
}

// MARK: At launch

#ifndef SIC_TESTING

static NSMutableDictionary *item(NSString *service, NSString *key) {
    return [@{ (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
               (__bridge id)kSecAttrService : service,
               (__bridge id)kSecAttrAccount : key,
               (__bridge id)kSecAttrSynchronizable : (__bridge id)kSecAttrSynchronizableAny } mutableCopy];
}

__attribute__((constructor)) static void signInCourier(void) {
    @autoreleasepool {
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:kNote];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) return;
        SICDeliver(path, NSUserDefaults.standardUserDefaults, ^NSData *(NSString *service, NSString *key) {
            NSMutableDictionary *query = item(service, key);
            query[(__bridge id)kSecReturnData] = @YES;
            CFTypeRef found = NULL;
            if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &found) != errSecSuccess) return nil;
            return CFBridgingRelease(found);
        }, ^BOOL(NSString *service, NSString *key, NSData *value) {
            NSMutableDictionary *query = item(service, key);
            SecItemDelete((__bridge CFDictionaryRef)query);
            // As the stores write theirs.
            query[(__bridge id)kSecAttrSynchronizable] = @YES;
            query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
            query[(__bridge id)kSecValueData] = value;
            return SecItemAdd((__bridge CFDictionaryRef)query, NULL) == errSecSuccess;
        });
    }
}

#endif
