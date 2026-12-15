#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// libtorrent 的最小桥接（Phase 0：加磁力 → 取元数据 → 看进度）
/// 线程模型：所有 libtorrent 调用都在内部串行队列；回调与日志派发到主线程
@interface BtBridge : NSObject

/// 元数据就绪：taskId、种子名、文件列表 [{index, path, size}]
@property (class, nonatomic, copy, nullable) void (^onMetadata)(NSString *taskId, NSString *name, NSArray<NSDictionary *> *files);

/// 状态：taskId、{name, hasMetadata, state, total, downloaded, peers, rate, error}
@property (class, nonatomic, copy, nullable) void (^onStatus)(NSString *taskId, NSDictionary *status);

/// 日志：任务Id 可为空
@property (class, nonatomic, copy, nullable) void (^onLog)(NSString *message);

+ (void)startWithSaveRoot:(NSString *)root;
+ (void)addMagnet:(NSString *)magnet taskId:(NSString *)taskId;
+ (void)removeTask:(NSString *)taskId;

@end

NS_ASSUME_NONNULL_END
