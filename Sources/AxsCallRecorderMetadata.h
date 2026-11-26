#pragma once
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>
#import "AxsCallRecorderPaths.h"

// Only AxsSpringTwelve-<UUID>.mp3 in the fixed real mobile directory.
// Missing/invalid metadata returns nil; never infer identity from filenames.
static inline BOOL AxsCallRecorderMetadataFilename(NSString *name) {
    if (![name isKindOfClass:NSString.class] || name.length != 56 ||
        ![name hasPrefix:@"AxsSpringTwelve-"] || ![name hasSuffix:@".mp3"]) return NO;
    NSString *uuid = [name substringWithRange:NSMakeRange(16,36)];
    NSUUID *parsed = [[NSUUID alloc] initWithUUIDString:uuid];
    return parsed && [parsed.UUIDString caseInsensitiveCompare:uuid] == NSOrderedSame;
}
static inline int AxsCallRecorderMetadataDirectory(void) {
    // /var is a system symlink on iOS. Walk its known real destination;
    // no user-controlled ancestor or final component may be a symlink.
    int fd = open("/", O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    for (NSString *part in @[@"private", @"var", @"mobile", @"Documents", @"CallRecordings"]) {
        if (fd < 0) break;
        int next = openat(fd, part.UTF8String, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        close(fd); fd = next;
    }
    return fd;
}
static inline BOOL AxsCallRecorderMetadataRegular(struct stat s) {
    return S_ISREG(s.st_mode) && s.st_nlink == 1 && (s.st_uid == 0 || s.st_uid == 501);
}
static inline BOOL AxsCallRecorderMetadataSame(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        AxsCallRecorderMetadataRegular(b);
}
static inline NSDictionary *AxsCallRecorderMetadataAudio(struct stat s) {
    return @{@"dev":[NSString stringWithFormat:@"%llu",(unsigned long long)s.st_dev],
             @"ino":[NSString stringWithFormat:@"%llu",(unsigned long long)s.st_ino],
             @"size":[NSString stringWithFormat:@"%llu",(unsigned long long)s.st_size]};
}
static inline BOOL AxsCallRecorderMetadataDirection(id value) {
    return [value isKindOfClass:NSString.class] &&
        ([@"incoming" isEqual:value] || [@"outgoing" isEqual:value] || [@"unknown" isEqual:value]);
}
static inline BOOL AxsCallRecorderMetadataPhone(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 128) return NO;
    // No names, URIs, control characters or arbitrary strings in this field.
    return [value rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location != NSNotFound &&
        [value rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
        @"0123456789+*#()- ."] invertedSet]].location == NSNotFound;
}
static inline NSDictionary *AxsCallRecorderMetadataRead(NSString *audioFilename) {
    @try {
        if (!AxsCallRecorderMetadataFilename(audioFilename)) return nil;
        int dir = AxsCallRecorderMetadataDirectory(); if (dir < 0) return nil;
        int audio = openat(dir,audioFilename.UTF8String,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK);
        NSString *side = [audioFilename stringByAppendingString:@".json"];
        int fd = openat(dir,side.UTF8String,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK);
        struct stat a={},s={},after={};
        BOOL ok = audio >= 0 && fd >= 0 && fstat(audio,&a)==0 && a.st_size>0 &&
            AxsCallRecorderMetadataRegular(a) && fstat(fd,&s)==0 && AxsCallRecorderMetadataRegular(s) &&
            (s.st_mode & 0777)==0600 && s.st_size>0 && s.st_size<=4096;
        NSMutableData *data = ok ? [NSMutableData dataWithLength:(NSUInteger)s.st_size] : nil;
        size_t done=0;
        while(ok && done<data.length) {
            ssize_t n=read(fd,(char *)data.mutableBytes+done,data.length-done);
            if(n<0 && errno==EINTR) continue;
            if(n<=0){ok=NO;break;} done+=(size_t)n;
        }
        if(ok) ok=fstat(fd,&after)==0 && AxsCallRecorderMetadataSame(s,after) &&
            fstatat(dir,audioFilename.UTF8String,&after,AT_SYMLINK_NOFOLLOW)==0 && AxsCallRecorderMetadataSame(a,after);
        if(fd>=0)close(fd);if(audio>=0)close(audio);close(dir);
        if(!ok)return nil;
        id object=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if(![object isKindOfClass:NSDictionary.class])return nil;
        NSDictionary *m=object;
        if(![m[@"schemaVersion"] isKindOfClass:NSNumber.class] ||
           CFGetTypeID((__bridge CFTypeRef)m[@"schemaVersion"])==CFBooleanGetTypeID() || ![m[@"schemaVersion"] isEqual:@1] ||
           !AxsCallRecorderMetadataDirection(m[@"direction"]) ||
           ![m[@"audio"] isEqual:AxsCallRecorderMetadataAudio(a)] ||
           (m[@"number"] && !AxsCallRecorderMetadataPhone(m[@"number"]))) return nil;
        // Return only the documented keys, never untrusted extra fields.
        NSMutableDictionary *result=[@{@"schemaVersion":@1,@"direction":m[@"direction"],@"audio":m[@"audio"]} mutableCopy];
        if(m[@"number"])result[@"number"]=m[@"number"];
        return [result copy];
    } @catch (__unused NSException *exception) { return nil; }
}

// Parent index adapter: caller must hold the same fixed directory and audio
// identity. We do not trust a caller-supplied directory for filesystem access.
static inline NSDictionary *AxsCallRecorderReadMetadata(int dirfd, NSString *audioName, const struct stat *audioInfo) {
    if (dirfd < 0 || !audioInfo) return nil;
    int fixed=AxsCallRecorderMetadataDirectory(); if(fixed<0)return nil;
    struct stat supplied={},canonical={};
    BOOL ok=fstat(dirfd,&supplied)==0 && fstat(fixed,&canonical)==0 &&
        supplied.st_dev==canonical.st_dev && supplied.st_ino==canonical.st_ino;
    close(fixed);if(!ok)return nil;
    NSDictionary *m=AxsCallRecorderMetadataRead(audioName);
    if(!m || ![m[@"audio"] isEqual:AxsCallRecorderMetadataAudio(*audioInfo)] ||
       !AxsCallRecorderMetadataRegular(*audioInfo)) return nil;
    return m;
}

// Call ONLY after helper success, final MP3 publication and independent audio
// validity check. No audio bytes or recording state are ever changed here.
static inline BOOL AxsCallRecorderMetadataWrite(NSString *audioName, NSDictionary *fields, const struct stat *validatedAudio) {
    @try {
        if(!AxsCallRecorderMetadataFilename(audioName) || !validatedAudio ||
           !AxsCallRecorderMetadataRegular(*validatedAudio) || validatedAudio->st_size<=0 ||
           !AxsCallRecorderMetadataDirection(fields[@"direction"]) ||
           (fields[@"number"] && !AxsCallRecorderMetadataPhone(fields[@"number"]))) return NO;
        int dir=AxsCallRecorderMetadataDirectory();if(dir<0)return NO;
        int audio=openat(dir,audioName.UTF8String,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK);
        struct stat a={};
        BOOL ok=audio>=0 && fstat(audio,&a)==0 && AxsCallRecorderMetadataSame(*validatedAudio,a);
        NSMutableDictionary *m=[@{@"schemaVersion":@1,@"direction":fields[@"direction"],@"audio":AxsCallRecorderMetadataAudio(a)} mutableCopy];
        if(fields[@"number"])m[@"number"]=fields[@"number"];
        NSData *data=ok?[NSJSONSerialization dataWithJSONObject:m options:0 error:NULL]:nil;
        ok=ok && data.length>0 && data.length<=4096;
        NSString *temp=[@".axs-metadata-" stringByAppendingString:NSUUID.UUID.UUIDString];
        int fd=ok?openat(dir,temp.UTF8String,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600):-1;
        ok=ok && fd>=0;
        struct stat s={};
        if(ok)ok=fchmod(fd,0600)==0 && fstat(fd,&s)==0 && AxsCallRecorderMetadataRegular(s);
        size_t done=0;
        while(ok && done<data.length){
            ssize_t n=write(fd,(const char *)data.bytes+done,data.length-done);
            if(n<0 && errno==EINTR)continue;
            if(n<=0){ok=NO;break;}done+=(size_t)n;
        }
        if(ok)ok=fsync(fd)==0 && fstatat(dir,audioName.UTF8String,&s,AT_SYMLINK_NOFOLLOW)==0 && AxsCallRecorderMetadataSame(a,s);
        if(fd>=0 && close(fd)!=0)ok=NO;
        NSString *side=[audioName stringByAppendingString:@".json"];
        // linkat never follows/overwrites an existing destination (including a
        // symlink). Readers reject the brief nlink=2 interval before unlink.
        if(ok)ok=linkat(dir,temp.UTF8String,dir,side.UTF8String,0)==0;
        if(fd>=0)unlinkat(dir,temp.UTF8String,0);
        if(ok)(void)fsync(dir);
        if(audio>=0)close(audio);close(dir);
        return ok;
    } @catch (__unused NSException *exception) { return NO; }
}
