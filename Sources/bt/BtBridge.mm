#import "BtBridge.h"

#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/alert.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/string_view.hpp>
#include <libtorrent/error_code.hpp>

#include <map>
#include <string>
#include <mutex>
#include <vector>

static lt::session *gSession = nullptr;
static std::string gSaveRoot;
static std::map<std::string, lt::torrent_handle> gHandles;   // taskId -> handle
static std::mutex gMutex;
static dispatch_queue_t gQueue = nullptr;
static BOOL gLoopScheduled = NO;

template <typename T>
static std::string bt_to_string(const T &v) {
    return std::string(v.data(), v.size());
}

static void bt_poll(void);

static void bt_schedule_poll(void) {
    if (gLoopScheduled) { return; }
    gLoopScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), gQueue, ^{
        bt_poll();
    });
}

static std::string bt_task_for_handle(const lt::torrent_handle &h) {
    for (auto &pair : gHandles) {
        if (pair.second == h) { return pair.first; }
    }
    return std::string();
}

static void bt_poll(void) {
    @autoreleasepool {
        std::vector<lt::alert *> alerts;
        {
            std::lock_guard<std::mutex> lock(gMutex);
            if (!gSession) { gLoopScheduled = NO; return; }
            gSession->pop_alerts(&alerts);
        }
        for (lt::alert *al : alerts) {
            if (auto *m = lt::alert_cast<lt::metadata_received_alert>(al)) {
                std::string taskId;
                NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
                NSString *name = @"";
                {
                    std::lock_guard<std::mutex> lock(gMutex);
                    taskId = bt_task_for_handle(m->handle);
                    if (taskId.empty()) { continue; }
                    auto ti = m->handle.torrent_file();
                    if (ti) {
                        name = [NSString stringWithUTF8String:bt_to_string(ti->name()).c_str()] ?: @"";
                        auto fs = ti->files();
                        for (int i = 0; i < fs.num_files(); i++) {
                            [files addObject:@{
                                @"index": @(i),
                                @"path": [NSString stringWithUTF8String:fs.file_path(i).c_str()] ?: @"",
                                @"size": @((long long)fs.file_size(i))
                            }];
                        }
                    }
                }
                NSString *tid = [NSString stringWithUTF8String:taskId.c_str()];
                void (^block)(NSString *, NSString *, NSArray<NSDictionary *> *) = BtBridge.onMetadata;
                if (block) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        block(tid, name, files);
                    });
                }
            }
            if (auto *e = lt::alert_cast<lt::torrent_error_alert>(al)) {
                std::string taskId;
                {
                    std::lock_guard<std::mutex> lock(gMutex);
                    taskId = bt_task_for_handle(e->handle);
                }
                if (taskId.empty()) { continue; }
                NSString *tid = [NSString stringWithUTF8String:taskId.c_str()];
                NSString *msg = [NSString stringWithUTF8String:e->error.message().c_str()] ?: @"error";
                void (^block)(NSString *, NSDictionary *) = BtBridge.onStatus;
                if (block) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        block(tid, @{ @"error": msg });
                    });
                }
            }
        }

        // 找回尚未登记的 handle（async_add_torrent 是异步的）
        if (gSession) {
            auto all = gSession->get_torrents();
            std::lock_guard<std::mutex> lock(gMutex);
            for (auto &h : all) {
                bool known = false;
                for (auto &pair : gHandles) {
                    if (pair.second == h) { known = true; break; }
                }
                if (known) { continue; }
                // 用名称+info_hash 无法直接反查；在 add 时已绑定 info_hash，
                // 这里通过名称匹配兜底（Phase 0 仅限测试）
                (void)h;
            }
        }

        // 周期性推送状态
        std::map<std::string, lt::torrent_handle> handlesCopy;
        {
            std::lock_guard<std::mutex> lock(gMutex);
            handlesCopy = gHandles;
        }
        for (auto &pair : handlesCopy) {
            const std::string &taskId = pair.first;
            lt::torrent_handle handle = pair.second;
            if (!handle.is_valid()) { continue; }
            lt::torrent_status st = handle.status();
            NSString *tid = [NSString stringWithUTF8String:taskId.c_str()];
            NSDictionary *dict = @{
                @"name": [NSString stringWithUTF8String:bt_to_string(st.name).c_str()] ?: @"",
                @"hasMetadata": @(st.has_metadata),
                @"state": @((int)st.state),
                @"total": @((long long)st.total_wanted),
                @"downloaded": @((long long)st.total_wanted_done),
                @"peers": @(st.num_peers),
                @"rate": @((long long)st.download_rate),
                @"error": @""
            };
            void (^block)(NSString *, NSDictionary *) = BtBridge.onStatus;
            if (block) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    block(tid, dict);
                });
            }
        }
        bt_schedule_poll();
    }
}

@implementation BtBridge

static void (^_onMetadata)(NSString *, NSString *, NSArray<NSDictionary *> *) = nil;
static void (^_onStatus)(NSString *, NSDictionary *) = nil;

+ (void (^)(NSString *, NSString *, NSArray<NSDictionary *> *))onMetadata {
    return _onMetadata;
}

+ (void)setOnMetadata:(void (^)(NSString *, NSString *, NSArray<NSDictionary *> *))block {
    _onMetadata = [block copy];
}

+ (void (^)(NSString *, NSDictionary *))onStatus {
    return _onStatus;
}

+ (void)setOnStatus:(void (^)(NSString *, NSDictionary *))block {
    _onStatus = [block copy];
}

+ (void)startWithSaveRoot:(NSString *)root {
    if (!gQueue) { gQueue = dispatch_queue_create("bt.bridge", DISPATCH_QUEUE_SERIAL); }
    std::string save = root.UTF8String;
    dispatch_async(gQueue, ^{
        std::lock_guard<std::mutex> lock(gMutex);
        if (gSession) { return; }
        gSaveRoot = save;
        lt::settings_pack sp;
        sp.set_int(lt::settings_pack::alert_mask, lt::alert_category::all);
        sp.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:6881");
        sp.set_bool(lt::settings_pack::enable_dht, true);
        sp.set_bool(lt::settings_pack::enable_lsd, true);
        sp.set_bool(lt::settings_pack::enable_upnp, true);
        sp.set_bool(lt::settings_pack::enable_natpmp, true);
        gSession = new lt::session(sp);
        bt_schedule_poll();
    });
}

+ (void)addMagnet:(NSString *)magnet taskId:(NSString *)taskId {
    if (!gQueue) { gQueue = dispatch_queue_create("bt.bridge", DISPATCH_QUEUE_SERIAL); }
    std::string uri = magnet.UTF8String;
    std::string tid = taskId.UTF8String;
    dispatch_async(gQueue, ^{
        std::lock_guard<std::mutex> lock(gMutex);
        if (!gSession) { return; }
        lt::error_code ec;
        lt::add_torrent_params atp = lt::parse_magnet_uri(uri, ec);
        if (ec) { return; }
        atp.save_path = gSaveRoot + "/" + tid;
        gSession->async_add_torrent(atp);
        // 立即尝试取 handle（通常异步注册完成后就能拿到）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), gQueue, ^{
            std::lock_guard<std::mutex> lk(gMutex);
            if (!gSession) { return; }
            for (auto &h : gSession->get_torrents()) {
                if (h.info_hashes() == atp.info_hashes) {
                    gHandles[tid] = h;
                    break;
                }
            }
        });
    });
}

+ (void)removeTask:(NSString *)taskId {
    if (!gQueue) { gQueue = dispatch_queue_create("bt.bridge", DISPATCH_QUEUE_SERIAL); }
    std::string tid = taskId.UTF8String;
    dispatch_async(gQueue, ^{
        std::lock_guard<std::mutex> lock(gMutex);
        auto it = gHandles.find(tid);
        if (it != gHandles.end() && gSession) {
            gSession->remove_torrent(it->second);
            gHandles.erase(it);
        }
    });
}

@end
