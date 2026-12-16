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

/// 流式播放支持
/// 布局：{ pieceLength: int, files: [{index, path, size, offset}] }（同步查询）
+ (nullable NSDictionary *)streamLayout:(NSString *)taskId;
/// 某文件内 [offset, offset+length) 的分片是否全部就绪（同步查询）
+ (BOOL)rangeReady:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length;
/// 把某文件内 [offset, offset+length) 标记为最高优先级（播放窗口）
+ (void)prioritizeRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length;
/// 清除某任务的全部分片优先级
+ (void)resetPriorities:(NSString *)taskId;

/// 只下所选文件（其余文件不下载、不写盘）
+ (void)setSelectedFiles:(NSString *)taskId indexes:(NSArray<NSNumber *> *)indexes;
/// 区间内已就绪分片覆盖的字节数（用于准备播放的百分比）
+ (int64_t)readyBytesInRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length;

/// 断点续传：请求保存 resume（写入 BtCache/<taskId>/resume.dat）
+ (void)requestSaveResume:(NSString *)taskId;
/// 启动恢复任务（优先用 resume.dat，否则退回 magnet）
+ (void)addRestoredTask:(NSString *)taskId magnet:(NSString *)magnet;

/// 暂停 / 继续任务
+ (void)setPaused:(NSString *)taskId paused:(BOOL)paused;
/// 把设置页改动（连接上限/并发任务数）即时应用到当前 session
+ (void)applyRuntimeSettings;

@end

NS_ASSUME_NONNULL_END
