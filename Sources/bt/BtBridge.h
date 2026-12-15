#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// libtorrent 的最小桥接（Phase 0：加磁力 → 取元数据 → 看进度）
@interface BtBridge : NSObject

/// 元数据就绪：taskId、种子名、文件列表 [{index, path, size}]
@property (class, nonatomic, copy, nullable) void (^onMetadata)(NSString *taskId, NSString *name, NSArray<NSDictionary *> *files);

/// 状态：taskId、{name, hasMetadata, state, total, downloaded, peers, rate, error}
@property (class, nonatomic, copy, nullable) void (^onStatus)(NSString *taskId, NSDictionary *status);

+ (void)startWithSaveRoot:(NSString *)root;
+ (void)addMagnet:(NSString *)magnet taskId:(NSString *)taskId;
+ (void)removeTask:(NSString *)taskId;

@end

NS_ASSUME_NONNULL_END
