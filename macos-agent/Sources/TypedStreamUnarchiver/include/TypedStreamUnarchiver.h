#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 解档 legacy typedstream。数据损坏或不是归档时返回 nil。
/// `NSUnarchiver` 遇到不一致的归档会抛 `NSException`，这里接住后返回 nil，避免调用方崩溃。
id _Nullable CBUnarchiveTypedStream(NSData *data);

/// 把对象写成 legacy typedstream。失败时返回 nil。
NSData * _Nullable CBArchiveTypedStream(id root);

NS_ASSUME_NONNULL_END
