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
/// 把某文件内 [offset, offset+length) 标记为最高优先级（播放窗口，兼容旧调用）
+ (void)prioritizeRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length;
/// 多 owner 优先级：同一任务可同时保留元数据准备/多条播放流/探测等窗口，合并计算 piece deadline。
/// deadlineMs 为当前首片 deadline；stepMs 为后续缺失片按顺序递增的步长；maxDeadlineMs 为封顶。
+ (void)setPriorityRange:(NSString *)taskId
                   owner:(NSString *)owner
               fileIndex:(int)fileIndex
                  offset:(int64_t)offset
                  length:(int64_t)length
              deadlineMs:(int)deadlineMs
           deadlineStepMs:(int)deadlineStepMs
            maxDeadlineMs:(int)maxDeadlineMs;
/// 当前阻塞片重申/重建（hard=NO 仅 reset+set 首片；hard=YES 清空任务 deadline 后按分层重建，触发 cancel_non_critical 重试）
+ (void)reassertPriorityRange:(NSString *)taskId owner:(NSString *)owner hard:(BOOL)hard;
/// 移除某个 owner 的优先级窗口（只重算并清理不再被任何 owner 覆盖的 piece）
+ (void)removePriorityRange:(NSString *)taskId owner:(NSString *)owner;
/// 清除某任务的全部 owner 优先级与 piece deadline
+ (void)clearPriorityRanges:(NSString *)taskId;
/// 清除某任务的全部分片优先级（兼容旧调用）
+ (void)resetPriorities:(NSString *)taskId;

/// 只下所选文件（其余文件不下载、不写盘）
+ (void)setSelectedFiles:(NSString *)taskId indexes:(NSArray<NSNumber *> *)indexes;
/// 区间内已就绪分片覆盖的字节数（用于准备播放的百分比）
+ (int64_t)readyBytesInRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length;

/// 断点续传：请求保存 resume（写入 BtCache/<taskId>/resume.dat）
+ (void)requestSaveResume:(NSString *)taskId;
/// 启动恢复任务（优先用 resume.dat，否则退回 magnet）；paused=YES 时恢复后保持暂停
+ (void)addRestoredTask:(NSString *)taskId magnet:(NSString *)magnet paused:(BOOL)paused;

/// 暂停 / 继续任务（用户手动：强制停止 / 恢复自动管理）
+ (void)setPaused:(NSString *)taskId paused:(BOOL)paused;
/// 无源/元数据卡住时：强制重新向 tracker / DHT 通告
+ (void)retryTask:(NSString *)taskId;
/// 退后台暂停全部运行中的任务（不改变用户手动暂停的标记）
+ (void)pauseAllForBackground;
/// 回前台恢复由退后台暂停的任务
+ (void)resumeAllFromBackground;
/// 把设置页改动（连接上限/并发任务数）即时应用到当前 session
+ (void)applyRuntimeSettings;

@end

NS_ASSUME_NONNULL_END
