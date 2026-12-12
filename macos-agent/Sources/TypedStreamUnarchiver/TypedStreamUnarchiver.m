#import "TypedStreamUnarchiver.h"

id CBUnarchiveTypedStream(NSData *data) {
    if (data == nil || data.length == 0) {
        return nil;
    }
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [NSUnarchiver unarchiveObjectWithData:data];
#pragma clang diagnostic pop
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

NSData *CBArchiveTypedStream(id root) {
    if (root == nil) {
        return nil;
    }
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [NSArchiver archivedDataWithRootObject:root];
#pragma clang diagnostic pop
    } @catch (__unused NSException *exception) {
        return nil;
    }
}
