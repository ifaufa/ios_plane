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
#include <libtorrent/error_code.hpp>
#include <libtorrent/string_view.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/download_priority.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/span.hpp>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <stdlib.h>
#include <fstream>
#include <exception>
#include <limits>
#include <map>
#include <set>
#include <string>
#include <vector>
#include <sys/stat.h>
#include <sys/types.h>

// 全部 libtorrent 访问都在 gQueue 串行执行（不需要互斥锁）
static lt::session *gSession = nullptr;
static std::string gSaveRoot;
static std::map<std::string, lt::torrent_handle> gHandles;   // taskId -> handle
static std::vector<std::pair<std::string, lt::info_hash_t>> gPending; // 等待 add_torrent_alert 绑定
static std::map<std::string, std::string> gLastStatus;       // 状态变化日志节流
static std::map<std::string, double> gLastStatusAt;          // 上次写状态日志的时间
static std::map<std::string, double> gLastHealthAt;          // 上次写连接健康日志的时间
struct BtPriorityRange {
    int fileIndex = -1;
    int64_t offset = 0;
    int64_t length = 0;
    int deadlineMs = 0;
    int deadlineStepMs = 0;
    int maxDeadlineMs = 0;
    double updatedAt = 0;
};
// taskId -> (owner -> range)，多窗口合并；不再使用单一 gDeadlines
static std::map<std::string, std::map<std::string, BtPriorityRange>> gPriorityRanges;
// taskId -> (piece -> 已下发的 deadlineMs)，用于增量 diff，避免误清其它 owner 的 piece
static std::map<std::string, std::map<int, int>> gAppliedDeadlines;
static std::map<std::string, std::set<int>> gSelected;       // 每个任务已选中的文件 index
static std::map<std::string, double> gLastResumeAt;          // 上次触发 save_resume_data 的时间
static std::set<std::string> gUserPaused;                    // 用户手动暂停的任务（需强制停止，清 auto_managed）
static std::set<std::string> gBackgroundPaused;              // 因退后台被暂停的任务（回前台恢复）
struct BtPeerStats {
    int total = 0;
    int connecting = 0;
    int handshaking = 0;
    int connected = 0;
    int seeds = 0;
    int choked = 0;
    int unchoked = 0;
    int utp = 0;
};
static std::map<std::string, BtPeerStats> gPeerStats;        // 最近一次连接健康统计（供状态回传）
static dispatch_queue_t gQueue = nullptr;

/// 对用户手动暂停的任务应用"强制停止"语义：清 auto_managed，否则队列管理器会自动恢复
static void bt_apply_user_paused(const std::string &tid, const lt::torrent_handle &h) {
    try {
        if (gUserPaused.count(tid)) {
            h.unset_flags(lt::torrent_flags::auto_managed);
            h.pause();
        }
        int maxPeers = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"bt.exp.maxPeers"];
        // 0/负数表示恢复 libtorrent 默认（不限，仍受全局 connections_limit 约束）
        h.set_max_connections(maxPeers > 0 ? maxPeers : -1);
    } catch (...) {}
}

static void BTLog(NSString *msg) {
    if (!msg) { return; }
    void (^block)(NSString *) = BtBridge.onLog;
    if (block) {
        dispatch_async(dispatch_get_main_queue(), ^{
            block(msg);
        });
    } else {
        NSLog(@"%@", msg);
    }
}

static void bt_ensure_queue(void) {
    if (!gQueue) {
        gQueue = dispatch_queue_create("bt.bridge", DISPATCH_QUEUE_SERIAL);
    }
}

static bool bt_priority_debug_enabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    return [ud objectForKey:@"bt.debug.priorityLog"] ? [ud boolForKey:@"bt.debug.priorityLog"] : NO;
}

static bool bt_file_selected(const std::string &tid, int fileIndex) {
    auto sit = gSelected.find(tid);
    if (sit == gSelected.end() || sit->second.empty()) { return true; }
    return sit->second.find(fileIndex) != sit->second.end();
}

static void bt_clear_priority_state(const std::string &tid);

/// 合并某任务所有 owner 的窗口，增量更新 piece deadline：
///  - 同一 owner 内按“缺失片顺序”分层：首片 lowestDeadline，后续每片 +step，封顶 max；
///  - 同一 piece 被多个 owner 覆盖时取最小 deadline；
///  - 只 reset 不再被任何 owner 覆盖的 piece；先清旧，再按 deadline 升序设置（让 0ms 片优先）。
static void bt_recompute_priorities(const std::string &tid, const lt::torrent_handle &handle, const char *reason = "") {
    try {
        if (!handle.is_valid()) { return; }
        auto ti = handle.torrent_file();
        if (!ti) { return; }
        auto fs = ti->files();
        int pieceLen = fs.piece_length();
        if (pieceLen <= 0) { return; }
        int numPieces = fs.num_pieces();
        if (numPieces <= 0) { return; }

        std::map<int, int> desired;
        auto rit = gPriorityRanges.find(tid);
        if (rit != gPriorityRanges.end()) {
            for (auto &kv : rit->second) {
                const BtPriorityRange &r = kv.second;
                if (r.fileIndex < 0 || r.fileIndex >= fs.num_files()) { continue; }
                if (!bt_file_selected(tid, r.fileIndex)) { continue; }
                int64_t fileOffset = fs.file_offset(r.fileIndex);
                int64_t fileSize = fs.file_size(r.fileIndex);
                int64_t relStart = std::max<int64_t>(0, r.offset);
                int64_t relEnd = std::min<int64_t>(fileSize, relStart + std::max<int64_t>(1, r.length));
                if (relEnd <= relStart) { continue; }
                int64_t absStart = fileOffset + relStart;
                int64_t absEnd = fileOffset + relEnd - 1;
                int first = (int)(absStart / pieceLen);
                int last = (int)(absEnd / pieceLen);
                if (first < 0) { first = 0; }
                if (last >= numPieces) { last = numPieces - 1; }
                if (first > last) { continue; }
                int missingOrdinal = 0;
                for (int p = first; p <= last; p++) {
                    if (p < 0 || p >= numPieces) { continue; }
                    if (handle.have_piece(lt::piece_index_t(p))) { continue; }
                    long long raw = (long long)r.deadlineMs;
                    if (r.deadlineStepMs > 0) {
                        raw += (long long)missingOrdinal * (long long)r.deadlineStepMs;
                    }
                    int d = (int)std::min<long long>((long long)r.maxDeadlineMs, raw);
                    if (d < r.deadlineMs) { d = r.deadlineMs; }
                    auto dit = desired.find(p);
                    if (dit == desired.end() || d < dit->second) {
                        desired[p] = d;
                    }
                    missingOrdinal += 1;
                }
            }
        }

        auto &old = gAppliedDeadlines[tid];
        std::map<int, int> next;
        std::vector<std::pair<int, int>> toApply; // (deadlineMs, piece)
        bool changed = false;
        for (auto &kv : desired) {
            int p = kv.first;
            int d = kv.second;
            if (p < 0 || p >= numPieces) { continue; }
            if (handle.have_piece(lt::piece_index_t(p))) { continue; }
            next[p] = d;
            auto oit = old.find(p);
            if (oit == old.end() || oit->second != d) {
                toApply.push_back(std::make_pair(d, p));
            }
        }
        // 先清掉不再需要的旧 deadline
        for (auto &kv : old) {
            int p = kv.first;
            if (next.find(p) == next.end()) {
                if (p >= 0 && p < numPieces && !handle.have_piece(lt::piece_index_t(p))) {
                    handle.reset_piece_deadline(lt::piece_index_t(p));
                }
                changed = true;
            }
        }
        // 按 deadline 升序应用：0ms 当前片必须先进入 time_critical 列表
        std::sort(toApply.begin(), toApply.end(), [](const std::pair<int, int> &a, const std::pair<int, int> &b) {
            if (a.first != b.first) { return a.first < b.first; }
            return a.second < b.second;
        });
        for (auto &item : toApply) {
            handle.set_piece_deadline(lt::piece_index_t(item.second), item.first);
            changed = true;
        }
        old = next;
        if (bt_priority_debug_enabled() && changed) {
            size_t ownerCount = (rit != gPriorityRanges.end()) ? rit->second.size() : 0;
            BTLog([NSString stringWithFormat:@"[BT] 优先级更新 task=%@ owners=%zu appliedPieces=%zu desiredPieces=%zu reason=%s",
                   [NSString stringWithUTF8String:tid.c_str()], ownerCount,
                   next.size(), desired.size(), reason ? reason : ""]);
        }
    } catch (std::exception const &e) {
        BTLog([NSString stringWithFormat:@"[BT] 优先级重算异常: %s", e.what()]);
    } catch (...) {
        BTLog(@"[BT] 优先级重算未知异常");
    }
}

static void bt_clear_priority_state(const std::string &tid) {
    try {
        auto hit = gHandles.find(tid);
        if (hit != gHandles.end() && hit->second.is_valid()) {
            auto ait = gAppliedDeadlines.find(tid);
            if (ait != gAppliedDeadlines.end()) {
                for (auto &kv : ait->second) {
                    hit->second.reset_piece_deadline(lt::piece_index_t(kv.first));
                }
            }
        }
    } catch (...) {}
    gAppliedDeadlines.erase(tid);
    gPriorityRanges.erase(tid);
    if (bt_priority_debug_enabled()) {
        BTLog([NSString stringWithFormat:@"[BT] 优先级清理 task=%@", [NSString stringWithUTF8String:tid.c_str()]]);
    }
}

static void bt_set_priority_range(const std::string &tid,
                                  const std::string &owner,
                                  int fileIndex,
                                  int64_t offset,
                                  int64_t length,
                                  int deadlineMs,
                                  int deadlineStepMs,
                                  int maxDeadlineMs) {
    try {
        auto hit = gHandles.find(tid);
        if (hit == gHandles.end() || !hit->second.is_valid()) { return; }
        lt::torrent_handle handle = hit->second;
        auto ti = handle.torrent_file();
        if (!ti) { return; }
        auto fs = ti->files();
        if (fileIndex < 0 || fileIndex >= fs.num_files()) { return; }
        if (!bt_file_selected(tid, fileIndex)) { return; }
        auto &owners = gPriorityRanges[tid];
        BtPriorityRange r;
        r.fileIndex = fileIndex;
        r.offset = std::max<int64_t>(0, offset);
        r.length = std::max<int64_t>(1, length);
        r.deadlineMs = std::max(0, deadlineMs);
        r.deadlineStepMs = std::max(0, deadlineStepMs);
        r.maxDeadlineMs = std::max(r.deadlineMs, maxDeadlineMs);
        r.updatedAt = CFAbsoluteTimeGetCurrent();
        owners[owner] = r;
        // 限制每任务 owner 数，避免大量历史连接窗口堆积；优先保留 prep: 元数据窗口
        const size_t kMaxOwners = 12;
        while (owners.size() > kMaxOwners) {
            std::string victim;
            double oldest = std::numeric_limits<double>::max();
            for (auto &kv : owners) {
                if (kv.first.rfind("prep:", 0) == 0) { continue; }
                if (kv.second.updatedAt <= oldest) {
                    oldest = kv.second.updatedAt;
                    victim = kv.first;
                }
            }
            if (victim.empty()) { break; }
            if (bt_priority_debug_enabled()) {
                BTLog([NSString stringWithFormat:@"[BT] 优先级淘汰 owner=%@ task=%@ owners=%zu",
                       [NSString stringWithUTF8String:victim.c_str()],
                       [NSString stringWithUTF8String:tid.c_str()], owners.size()]);
            }
            owners.erase(victim);
        }
        bt_recompute_priorities(tid, handle, "setPriorityRange");
    } catch (std::exception const &e) {
        BTLog([NSString stringWithFormat:@"[BT] setPriorityRange 异常: %s", e.what()]);
    } catch (...) {
        BTLog(@"[BT] setPriorityRange 未知异常");
    }
}

/// 某 owner 范围内，按 offset 升序找到第一个缺失 piece；没有返回 -1
static int bt_owner_first_missing_piece(const std::string &tid,
                                        const lt::torrent_handle &handle,
                                        const BtPriorityRange &r) {
    try {
        auto ti = handle.torrent_file();
        if (!ti) { return -1; }
        auto fs = ti->files();
        if (r.fileIndex < 0 || r.fileIndex >= fs.num_files()) { return -1; }
        if (!bt_file_selected(tid, r.fileIndex)) { return -1; }
        int64_t pieceLen = fs.piece_length();
        int numPieces = fs.num_pieces();
        if (pieceLen <= 0 || numPieces <= 0) { return -1; }
        int64_t fileOffset = fs.file_offset(r.fileIndex);
        int64_t fileSize = fs.file_size(r.fileIndex);
        int64_t relStart = std::max<int64_t>(0, r.offset);
        int64_t relEnd = std::min<int64_t>(fileSize, relStart + std::max<int64_t>(1, r.length));
        if (relEnd <= relStart) { return -1; }
        int64_t absStart = fileOffset + relStart;
        int64_t absEnd = fileOffset + relEnd - 1;
        int first = (int)(absStart / pieceLen);
        int last = (int)(absEnd / pieceLen);
        if (first < 0) { first = 0; }
        if (last >= numPieces) { last = numPieces - 1; }
        for (int p = first; p <= last; p++) {
            if (!handle.have_piece(lt::piece_index_t(p))) { return p; }
        }
        return -1;
    } catch (...) {
        return -1;
    }
}

/// 阻塞片重申/重建
///  - hard=false：仅重置并立即重新设置该 owner 第一个缺失 piece（0ms），不动其它片
///  - hard=true：清空该任务所有已下发 deadline，再按分层规则重建（首片加入会触发 libtorrent cancel_non_critical）
static void bt_reassert_priority_range(const std::string &tid,
                                       const std::string &owner,
                                       bool hard) {
    try {
        auto hit = gHandles.find(tid);
        if (hit == gHandles.end() || !hit->second.is_valid()) { return; }
        lt::torrent_handle handle = hit->second;
        auto rit = gPriorityRanges.find(tid);
        if (rit == gPriorityRanges.end()) { return; }
        auto oit = rit->second.find(owner);
        if (oit == rit->second.end()) { return; }
        int target = bt_owner_first_missing_piece(tid, handle, oit->second);
        if (target < 0) { return; }

        if (hard) {
            auto ait = gAppliedDeadlines.find(tid);
            if (ait != gAppliedDeadlines.end()) {
                for (auto &kv : ait->second) {
                    int p = kv.first;
                    if (p >= 0 && !handle.have_piece(lt::piece_index_t(p))) {
                        handle.reset_piece_deadline(lt::piece_index_t(p));
                    }
                }
            }
            gAppliedDeadlines.erase(tid);
            bt_recompute_priorities(tid, handle, "reassertHard");
            BTLog([NSString stringWithFormat:@"[BT] 重建关键片请求 task=%@ owner=%@ piece=%d",
                   [NSString stringWithUTF8String:tid.c_str()],
                   [NSString stringWithUTF8String:owner.c_str()], target]);
        } else {
            handle.reset_piece_deadline(lt::piece_index_t(target));
            auto &old = gAppliedDeadlines[tid];
            old.erase(target);
            handle.set_piece_deadline(lt::piece_index_t(target), 0);
            old[target] = 0;
            bt_recompute_priorities(tid, handle, "reassertSoft");
            if (bt_priority_debug_enabled()) {
                BTLog([NSString stringWithFormat:@"[BT] 重申关键片 task=%@ owner=%@ piece=%d",
                       [NSString stringWithUTF8String:tid.c_str()],
                       [NSString stringWithUTF8String:owner.c_str()], target]);
            }
        }
    } catch (std::exception const &e) {
        BTLog([NSString stringWithFormat:@"[BT] reassert 异常: %s", e.what()]);
    } catch (...) {
        BTLog(@"[BT] reassert 未知异常");
    }
}

static std::string bt_to_string(const lt::string_view &v) {
    return std::string(v.data(), v.size());
}
static std::string bt_to_string(const std::string &v) {
    return v;
}

static std::string bt_task_for_handle(const lt::torrent_handle &h) {
    for (auto &pair : gHandles) {
        if (pair.second == h) { return pair.first; }
    }
    return std::string();
}

/// 把 pending 里未绑定的任务，与 session 当前的 torrent 列表按 info_hash 对齐
static void bt_resolve_pending(void) {
    if (!gSession || gPending.empty()) { return; }
    try {
        auto all = gSession->get_torrents();
        for (auto &h : all) {
            if (bt_task_for_handle(h).empty() == false) { continue; }
            for (auto it = gPending.begin(); it != gPending.end(); ++it) {
                if (h.info_hashes() == it->second) {
                    gHandles[it->first] = h;
                    bt_apply_user_paused(it->first, h);
                    BTLog([NSString stringWithFormat:@"[BT] 绑定 handle 成功 taskId=%@",
                           [NSString stringWithUTF8String:it->first.c_str()]]);
                    gPending.erase(it);
                    break;
                }
            }
        }
    } catch (std::exception const &e) {
        BTLog([NSString stringWithFormat:@"[BT] resolve 异常: %s", e.what()]);
    } catch (...) {
        BTLog(@"[BT] resolve 未知异常");
    }
}

static void bt_poll(void);

static void bt_schedule_next(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), gQueue, ^{
        bt_poll();
    });
}

static void bt_alert_log(const char *name, lt::alert *a) {
    if (!a) { return; }
    std::string msg;
    try { msg = a->message(); } catch (...) { msg = "?"; }
    // 过滤回环接口对 tracker 的必然"不可达"噪音
    if (std::string(name) == "tracker_error" && msg.find("127.0.0.1") != std::string::npos) { return; }
    // 过滤 UDP socket 的 uTP 监听日志（已禁用 uTP，这条只是 UDP/DHT 共用 socket 的回显）
    if (std::string(name) == "listen_succeeded" && msg.find("[uTP]") != std::string::npos) { return; }
    BTLog([NSString stringWithFormat:@"[BT] alert %s: %s", name, msg.c_str()]);
}

static void bt_poll(void) {
    @autoreleasepool {
        if (!gSession) { return; }

        std::vector<lt::alert *> alerts;
        try {
            gSession->pop_alerts(&alerts);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] pop_alerts 异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] pop_alerts 未知异常");
        }

        for (lt::alert *al : alerts) {
            try {
                if (lt::alert_cast<lt::listen_succeeded_alert>(al)) { bt_alert_log("listen_succeeded", al); }
                if (lt::alert_cast<lt::listen_failed_alert>(al)) { bt_alert_log("listen_failed", al); }
                if (lt::alert_cast<lt::dht_bootstrap_alert>(al)) { bt_alert_log("dht_bootstrap", al); }
                if (lt::alert_cast<lt::dht_error_alert>(al)) { bt_alert_log("dht_error", al); }
                if (lt::alert_cast<lt::tracker_error_alert>(al)) { bt_alert_log("tracker_error", al); }
                if (lt::alert_cast<lt::tracker_reply_alert>(al)) { bt_alert_log("tracker_reply", al); }
                if (lt::alert_cast<lt::portmap_alert>(al)) { bt_alert_log("portmap", al); }
                if (lt::alert_cast<lt::portmap_error_alert>(al)) { bt_alert_log("portmap_error", al); }
                if (auto *ra = lt::alert_cast<lt::save_resume_data_alert>(al)) {
                    std::string tid = bt_task_for_handle(ra->handle);
                    if (!tid.empty()) {
                        try {
                            std::vector<char> buf = lt::write_resume_data_buf(ra->params);
                            std::string path = gSaveRoot + "/" + tid + "/resume.dat";
                            FILE *f = std::fopen(path.c_str(), "wb");
                            if (f) {
                                std::fwrite(buf.data(), 1, buf.size(), f);
                                std::fclose(f);
                            }
                        } catch (...) {}
                    }
                }
                if (lt::alert_cast<lt::save_resume_data_failed_alert>(al)) { bt_alert_log("save_resume_failed", al); }
                if (auto *a = lt::alert_cast<lt::add_torrent_alert>(al)) {
                    if (a->error) {
                        BTLog([NSString stringWithFormat:@"[BT] add_torrent 错误: %s",
                               a->error.message().c_str()]);
                    } else if (bt_task_for_handle(a->handle).empty()) {
                        // 按 info_hash 匹配 pending
                        for (auto it = gPending.begin(); it != gPending.end(); ++it) {
                            if (a->handle.info_hashes() == it->second) {
                                gHandles[it->first] = a->handle;
                                bt_apply_user_paused(it->first, a->handle);
                                BTLog([NSString stringWithFormat:@"[BT] 绑定 handle 成功 taskId=%@",
                                       [NSString stringWithUTF8String:it->first.c_str()]]);
                                gPending.erase(it);
                                break;
                            }
                        }
                    }
                }
                if (auto *m = lt::alert_cast<lt::metadata_received_alert>(al)) {
                    std::string taskId = bt_task_for_handle(m->handle);
                    if (taskId.empty()) { continue; }
                    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
                    NSString *name = @"";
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
                    NSString *tid = [NSString stringWithUTF8String:taskId.c_str()];
                    void (^block)(NSString *, NSString *, NSArray<NSDictionary *> *) = BtBridge.onMetadata;
                    if (block) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            block(tid, name, files);
                        });
                    }
                }
                if (auto *e = lt::alert_cast<lt::torrent_error_alert>(al)) {
                    std::string taskId = bt_task_for_handle(e->handle);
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
            } catch (std::exception const &e) {
                BTLog([NSString stringWithFormat:@"[BT] alert 处理异常: %s", e.what()]);
            } catch (...) {
                BTLog(@"[BT] alert 处理未知异常");
            }
        }

        bt_resolve_pending();

        std::map<std::string, lt::torrent_handle> handlesCopy = gHandles;
        for (auto &pair : handlesCopy) {
            try {
                const std::string &taskId = pair.first;
                lt::torrent_handle handle = pair.second;
                if (!handle.is_valid()) { continue; }
                lt::torrent_status st = handle.status();
                NSString *tid = [NSString stringWithUTF8String:taskId.c_str()];
                NSString *name = [NSString stringWithUTF8String:bt_to_string(st.name).c_str()] ?: @"";
                std::string summary = "state=" + std::to_string((int)st.state)
                    + " peers=" + std::to_string((int)st.num_peers)
                    + " dl=" + std::to_string((long long)st.total_wanted_done)
                    + " total=" + std::to_string((long long)st.total_wanted)
                    + " rate=" + std::to_string((long long)st.download_rate);
                auto prev = gLastStatus.find(taskId);
                double now = CFAbsoluteTimeGetCurrent();
                auto prevTime = gLastStatusAt.find(taskId);
                bool due = (prevTime == gLastStatusAt.end()) || (now - prevTime->second >= 2.0);
                if ((prev == gLastStatus.end() || prev->second != summary) && due) {
                    gLastStatus[taskId] = summary;
                    gLastStatusAt[taskId] = now;
                    BTLog([NSString stringWithFormat:@"[BT] 状态 taskId=%@ %s", tid, summary.c_str()]);
                }

                // 每 5 秒更新一次连接健康统计（同时缓存给 UI/状态回传：已连/未choke/种子等）
                auto healthTime = gLastHealthAt.find(taskId);
                if (healthTime == gLastHealthAt.end() || now - healthTime->second >= 5.0) {
                    gLastHealthAt[taskId] = now;
                    try {
                        std::vector<lt::peer_info> peers;
                        handle.get_peer_info(peers);
                        BtPeerStats stats;
                        stats.total = (int)peers.size();
                        long long downSum = 0;
                        for (const auto &p : peers) {
                            if (p.flags & lt::peer_info::connecting) { stats.connecting++; continue; }
                            if (p.flags & lt::peer_info::handshake) { stats.handshaking++; continue; }
                            stats.connected++;
                            if (p.flags & lt::peer_info::seed) { stats.seeds++; }
                            if (p.flags & lt::peer_info::remote_choked) { stats.choked++; } else { stats.unchoked++; }
                            if (p.flags & lt::peer_info::utp_socket) { stats.utp++; }
                            downSum += p.down_speed;
                        }
                        gPeerStats[taskId] = stats;
                        BTLog([NSString stringWithFormat:
                               @"[BT] 连接健康 taskId=%@ 总=%d 连接中=%d 握手=%d 已连=%d 种子=%d 被choke=%d 未choke=%d uTP=%d 下行=%lldKB/s",
                               tid, stats.total, stats.connecting, stats.handshaking,
                               stats.connected, stats.seeds, stats.choked, stats.unchoked, stats.utp, downSum / 1024]);
                    } catch (...) {
                        BTLog([NSString stringWithFormat:@"[BT] 连接健康 读取失败 taskId=%@", tid]);
                    }
                }
                // 每 20 秒自动保存一次 resume（用于断点续传 / 重启恢复）
                auto resumeTime = gLastResumeAt.find(taskId);
                if (resumeTime == gLastResumeAt.end() || now - resumeTime->second >= 20.0) {
                    gLastResumeAt[taskId] = now;
                    try {
                        if (handle.torrent_file()) {
                            handle.save_resume_data(lt::torrent_handle::save_info_dict);
                        }
                    } catch (...) {}
                }
                NSString *errText = @"";
                if (st.errc) {
                    errText = [NSString stringWithUTF8String:st.errc.message().c_str()] ?: @"error";
                }
                BtPeerStats ps;
                auto psIt = gPeerStats.find(taskId);
                if (psIt != gPeerStats.end()) { ps = psIt->second; }
                NSDictionary *dict = @{
                    @"name": name,
                    @"hasMetadata": @(st.has_metadata),
                    @"state": @((int)st.state),
                    @"total": @((long long)st.total_wanted),
                    @"downloaded": @((long long)st.total_wanted_done),
                    @"peers": @(st.num_peers),
                    @"connectedPeers": @(ps.connected),
                    @"seedPeers": @(ps.seeds),
                    @"unchokedPeers": @(ps.unchoked),
                    @"connectingPeers": @(ps.connecting),
                    @"handshakingPeers": @(ps.handshaking),
                    @"rate": @((long long)st.download_rate),
                    @"error": errText,
                    @"paused": @(handle.is_paused() || gUserPaused.count(taskId) > 0)
                };
                void (^block)(NSString *, NSDictionary *) = BtBridge.onStatus;
                if (block) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        block(tid, dict);
                    });
                }
            } catch (std::exception const &e) {
                BTLog([NSString stringWithFormat:@"[BT] status 异常: %s", e.what()]);
            } catch (...) {
                BTLog(@"[BT] status 未知异常");
            }
        }

        bt_schedule_next();   // 每轮都重新调度（原实现只跑了一次）
    }
}

@implementation BtBridge

static void (^_onMetadata)(NSString *, NSString *, NSArray<NSDictionary *> *) = nil;
static void (^_onStatus)(NSString *, NSDictionary *) = nil;
static void (^_onLog)(NSString *) = nil;

+ (void (^)(NSString *, NSString *, NSArray<NSDictionary *> *))onMetadata { return _onMetadata; }
+ (void)setOnMetadata:(void (^)(NSString *, NSString *, NSArray<NSDictionary *> *))block { _onMetadata = [block copy]; }
+ (void (^)(NSString *, NSDictionary *))onStatus { return _onStatus; }
+ (void)setOnStatus:(void (^)(NSString *, NSDictionary *))block { _onStatus = [block copy]; }
+ (void (^)(NSString *))onLog { return _onLog; }
+ (void)setOnLog:(void (^)(NSString *))block { _onLog = [block copy]; }

+ (void)startWithSaveRoot:(NSString *)root {
    bt_ensure_queue();

    static BOOL installedTerminate = NO;
    if (!installedTerminate) {
        installedTerminate = YES;
        std::set_terminate([]() {
            NSLog(@"[BT] std::terminate (C++ 未捕获异常)");
            std::abort();
        });
    }

    std::string save = root.UTF8String;
    dispatch_async(gQueue, ^{
        if (gSession) { return; }
        try {
            gSaveRoot = save;
            lt::settings_pack sp;
            sp.set_int(lt::settings_pack::alert_mask, lt::alert_category::all);
            // 实验配置（设置 → 磁力下载（BT）→ 实验设置；默认保持原组合）
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            BOOL useUTP = [ud objectForKey:@"bt.exp.utp"] ? [ud boolForKey:@"bt.exp.utp"] : NO;
            // 默认：优先但不强制（1）；用户显式保存的值优先
            NSInteger encMode = [ud objectForKey:@"bt.exp.encMode"] ? [ud integerForKey:@"bt.exp.encMode"] : 1;
            BOOL useUPnP = [ud objectForKey:@"bt.exp.upnp"] ? [ud boolForKey:@"bt.exp.upnp"] : YES;
            BOOL useDHT = [ud objectForKey:@"bt.exp.dht"] ? [ud boolForKey:@"bt.exp.dht"] : YES;
            BOOL useLSD = [ud objectForKey:@"bt.exp.lsd"] ? [ud boolForKey:@"bt.exp.lsd"] : NO;
            BOOL randomPort = [ud boolForKey:@"bt.exp.randomPort"];
            int connSpeed = (int)[ud integerForKey:@"bt.exp.connectionSpeed"];
            if (connSpeed <= 0) { connSpeed = 50; }
            int maxPeers = (int)[ud integerForKey:@"bt.exp.maxPeers"];
            int peerTimeout = (int)[ud integerForKey:@"bt.exp.peerConnectTimeout"];
            if (peerTimeout <= 0) { peerTimeout = 15; }
            int handshakeTimeout = (int)[ud integerForKey:@"bt.exp.handshakeTimeout"];
            if (handshakeTimeout <= 0) { handshakeTimeout = 10; }
            int listenPort = randomPort ? (20000 + (int)(arc4random_uniform(20000))) : 6881;
            sp.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + std::to_string(listenPort));
            sp.set_bool(lt::settings_pack::enable_dht, useDHT);
            sp.set_bool(lt::settings_pack::enable_lsd, useLSD);
            sp.set_bool(lt::settings_pack::enable_upnp, useUPnP);
            sp.set_bool(lt::settings_pack::enable_natpmp, useUPnP);
            sp.set_bool(lt::settings_pack::enable_outgoing_utp, useUTP);
            sp.set_bool(lt::settings_pack::enable_incoming_utp, useUTP);
            int encPolicy = encMode == 1 ? lt::settings_pack::pe_enabled
                           : (encMode == 2 ? lt::settings_pack::pe_disabled : lt::settings_pack::pe_forced);
            sp.set_int(lt::settings_pack::out_enc_policy, encPolicy);
            sp.set_int(lt::settings_pack::in_enc_policy, encPolicy);
            sp.set_bool(lt::settings_pack::announce_to_all_trackers, true);
            sp.set_bool(lt::settings_pack::announce_to_all_tiers, true);
            int connLimit = (int)[ud integerForKey:@"bt.connectionsLimit"];
            if (connLimit <= 0) { connLimit = 200; }
            int maxActive = (int)[ud integerForKey:@"bt.maxActive"];
            if (maxActive <= 0) { maxActive = 1; }
            sp.set_int(lt::settings_pack::connections_limit, connLimit);
            sp.set_int(lt::settings_pack::connection_speed, connSpeed);
            sp.set_int(lt::settings_pack::active_downloads, maxActive);
            sp.set_int(lt::settings_pack::active_seeds, maxActive);
            sp.set_int(lt::settings_pack::active_limit, std::max(4, maxActive * 2));
            sp.set_int(lt::settings_pack::peer_connect_timeout, peerTimeout);
            sp.set_int(lt::settings_pack::handshake_timeout, handshakeTimeout);
            BTLog([NSString stringWithFormat:@"[BT] 使用监听端口 %d 连接上限=%d 并发任务=%d 连接速率=%d",
                   listenPort, connLimit, maxActive, connSpeed]);
            BTLog([NSString stringWithFormat:@"[BT] 实验配置：uTP=%@ 加密=%ld(0强制/1优先/2关闭) UPnP=%@ DHT=%@ LSD=%@ 随机端口=%@ 每任务peer上限=%d peer连接超时=%ds 握手超时=%ds",
                   useUTP ? @"开" : @"关", (long)encMode, useUPnP ? @"开" : @"关",
                   useDHT ? @"开" : @"关", useLSD ? @"开" : @"关",
                   randomPort ? @"是" : @"否", maxPeers, peerTimeout, handshakeTimeout]);
            gSession = new lt::session(sp);
            BTLog(@"[BT] session 已创建");
            bt_schedule_next();
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] start 异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] start 未知异常");
        }
    });
}

+ (void)addMagnet:(NSString *)magnet taskId:(NSString *)taskId {
    bt_ensure_queue();
    std::string uri = magnet ? magnet.UTF8String : "";
    std::string tid = taskId ? taskId.UTF8String : "";
    dispatch_async(gQueue, ^{
        if (!gSession) {
            BTLog(@"[BT] addMagnet 失败：session 未创建");
            return;
        }
        try {
            BTLog([NSString stringWithFormat:@"[BT] addMagnet 开始 taskId=%@",
                   [NSString stringWithUTF8String:tid.c_str()]]);
            lt::error_code ec;
            lt::add_torrent_params atp = lt::parse_magnet_uri(uri, ec);
            if (ec) {
                BTLog([NSString stringWithFormat:@"[BT] parse 失败: %s", ec.message().c_str()]);
                return;
            }
            atp.save_path = gSaveRoot + "/" + tid;
            ::mkdir(atp.save_path.c_str(), 0755);
            BTLog(@"[BT] parse 成功");
            gPending.push_back(std::make_pair(tid, atp.info_hashes));
            gSession->async_add_torrent(atp);
            BTLog(@"[BT] async_add 完成");
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] addMagnet 异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] addMagnet 未知异常");
        }
    });
}

+ (void)removeTask:(NSString *)taskId {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    dispatch_async(gQueue, ^{
        try {
            // 先清理该任务的优先级（在移除 handle 前 reset deadline），再移除 torrent
            bt_clear_priority_state(tid);
            auto it = gHandles.find(tid);
            if (it != gHandles.end() && gSession) {
                gSession->remove_torrent(it->second);
                gHandles.erase(it);
            }
            for (auto iter = gPending.begin(); iter != gPending.end(); ++iter) {
                if (iter->first == tid) { gPending.erase(iter); break; }
            }
            gSelected.erase(tid);
            gUserPaused.erase(tid);
            gBackgroundPaused.erase(tid);
            gLastResumeAt.erase(tid);
            gLastStatus.erase(tid);
            gLastStatusAt.erase(tid);
            gLastHealthAt.erase(tid);
            gPeerStats.erase(tid);
            BTLog([NSString stringWithFormat:@"[BT] 移除任务 %@", taskId]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] remove 异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] remove 未知异常");
        }
    });
}

#pragma mark - 流式播放（Phase 0 第 3 步）

+ (nullable NSDictionary *)streamLayout:(NSString *)taskId {
    bt_ensure_queue();
    __block NSDictionary *result = nil;
    dispatch_sync(gQueue, ^{
        @autoreleasepool {
            try {
                std::string tid = taskId ? taskId.UTF8String : "";
                auto it = gHandles.find(tid);
                if (it == gHandles.end() || !it->second.is_valid()) { return; }
                auto ti = it->second.torrent_file();
                if (!ti) { return; }
                auto fs = ti->files();
                NSMutableArray *files = [NSMutableArray array];
                for (int i = 0; i < fs.num_files(); i++) {
                    [files addObject:@{
                        @"index": @(i),
                        @"path": [NSString stringWithUTF8String:fs.file_path(i).c_str()] ?: @"",
                        @"size": @((long long)fs.file_size(i)),
                        @"offset": @((long long)fs.file_offset(i))
                    }];
                }
                result = @{ @"pieceLength": @(fs.piece_length()), @"files": files };
            } catch (...) {
                result = nil;
            }
        }
    });
    return result;
}

+ (BOOL)rangeReady:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length {
    bt_ensure_queue();
    __block BOOL ready = NO;
    dispatch_sync(gQueue, ^{
        try {
            std::string tid = taskId ? taskId.UTF8String : "";
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) { return; }
            auto ti = it->second.torrent_file();
            if (!ti) { return; }
            auto fs = ti->files();
            if (fileIndex < 0 || fileIndex >= fs.num_files()) { return; }
            int64_t fileOffset = fs.file_offset(fileIndex);
            int64_t fileSize = fs.file_size(fileIndex);
            int64_t relStart = std::max<int64_t>(0, offset);
            int64_t relEnd = std::min<int64_t>(fileSize, relStart + std::max<int64_t>(1, length));
            if (relEnd <= relStart) { return; }
            int64_t absStart = fileOffset + relStart;
            int64_t absEnd = fileOffset + relEnd - 1;
            int64_t pieceLen = fs.piece_length();
            if (pieceLen <= 0) { return; }
            int first = (int)(absStart / pieceLen);
            int last = (int)(absEnd / pieceLen);
            for (int p = first; p <= last; p++) {
                if (!it->second.have_piece(lt::piece_index_t(p))) { return; }
            }
            ready = YES;
        } catch (...) {
            ready = NO;
        }
    });
    return ready;
}

+ (void)prioritizeRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length {
    // 兼容旧调用：单窗口，用独立 owner 覆盖（新的多 owner 调度不再使用此路径）
    [self setPriorityRange:taskId owner:@"legacy" fileIndex:fileIndex offset:offset length:length
                deadlineMs:0 deadlineStepMs:0 maxDeadlineMs:0];
}

+ (void)setPriorityRange:(NSString *)taskId
                   owner:(NSString *)owner
               fileIndex:(int)fileIndex
                  offset:(int64_t)offset
                  length:(int64_t)length
              deadlineMs:(int)deadlineMs
           deadlineStepMs:(int)deadlineStepMs
            maxDeadlineMs:(int)maxDeadlineMs {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    std::string own = (owner && owner.length > 0) ? owner.UTF8String : "legacy";
    dispatch_async(gQueue, ^{
        bt_set_priority_range(tid, own, fileIndex, offset, length,
                              deadlineMs, deadlineStepMs, maxDeadlineMs);
    });
}

+ (void)reassertPriorityRange:(NSString *)taskId owner:(NSString *)owner hard:(BOOL)hard {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    std::string own = (owner && owner.length > 0) ? owner.UTF8String : "legacy";
    dispatch_async(gQueue, ^{
        bt_reassert_priority_range(tid, own, hard == YES);
    });
}

+ (void)removePriorityRange:(NSString *)taskId owner:(NSString *)owner {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    std::string own = (owner && owner.length > 0) ? owner.UTF8String : "legacy";
    dispatch_async(gQueue, ^{
        try {
            auto hit = gHandles.find(tid);
            auto rit = gPriorityRanges.find(tid);
            if (rit != gPriorityRanges.end()) {
                rit->second.erase(own);
                if (rit->second.empty()) { gPriorityRanges.erase(rit); }
            } else {
                gPriorityRanges.erase(tid);
            }
            if (hit != gHandles.end() && hit->second.is_valid()) {
                bt_recompute_priorities(tid, hit->second, "removePriorityRange");
            } else {
                gAppliedDeadlines.erase(tid);
            }
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] removePriorityRange 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (void)clearPriorityRanges:(NSString *)taskId {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    dispatch_async(gQueue, ^{
        bt_clear_priority_state(tid);
    });
}

+ (void)resetPriorities:(NSString *)taskId {
    [self clearPriorityRanges:taskId];
}

#pragma mark - M1：只下所选文件 / 进度 / 断点续传

+ (void)setSelectedFiles:(NSString *)taskId indexes:(NSArray<NSNumber *> *)indexes {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    std::vector<int> list;
    for (NSNumber *n in indexes ?: @[]) { list.push_back(n.intValue); }
    dispatch_async(gQueue, ^{
        try {
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) { return; }
            lt::torrent_handle handle = it->second;
            auto ti = handle.torrent_file();
            if (!ti) { return; }
            auto fs = ti->files();
            int n = fs.num_files();
            std::vector<lt::download_priority_t> prio((size_t)n, lt::dont_download);
            std::set<int> sel;
            for (int idx : list) {
                if (idx >= 0 && idx < n) {
                    prio[(size_t)idx] = lt::default_priority;
                    sel.insert(idx);
                }
            }
            // 变更选择时去掉未选文件的 owner 窗口，再按剩余窗口重算（不粗暴清掉全部）
            auto rit = gPriorityRanges.find(tid);
            if (rit != gPriorityRanges.end()) {
                for (auto iter = rit->second.begin(); iter != rit->second.end();) {
                    if (sel.find(iter->second.fileIndex) == sel.end()) {
                        iter = rit->second.erase(iter);
                    } else {
                        ++iter;
                    }
                }
                if (rit->second.empty()) { gPriorityRanges.erase(rit); }
            }
            gSelected[tid] = sel;
            handle.prioritize_files(prio);
            bt_recompute_priorities(tid, handle, "setSelectedFiles");
            BTLog([NSString stringWithFormat:@"[BT] 选择文件 %lu/%d 个 @%@",
                   (unsigned long)sel.size(), n, taskId]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] setSelectedFiles 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (int64_t)readyBytesInRange:(NSString *)taskId fileIndex:(int)fileIndex offset:(int64_t)offset length:(int64_t)length {
    bt_ensure_queue();
    __block int64_t ready = 0;
    dispatch_sync(gQueue, ^{
        try {
            std::string tid = taskId ? taskId.UTF8String : "";
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) { return; }
            auto ti = it->second.torrent_file();
            if (!ti) { return; }
            auto fs = ti->files();
            if (fileIndex < 0 || fileIndex >= fs.num_files()) { return; }
            int64_t fileOffset = fs.file_offset(fileIndex);
            int64_t fileSize = fs.file_size(fileIndex);
            int64_t relStart = std::max<int64_t>(0, offset);
            int64_t relEnd = std::min<int64_t>(fileSize, relStart + std::max<int64_t>(1, length));
            if (relEnd <= relStart) { return; }
            int64_t absStart = fileOffset + relStart;
            int64_t absEnd = fileOffset + relEnd - 1;
            int64_t pieceLen = fs.piece_length();
            if (pieceLen <= 0) { return; }
            int first = (int)(absStart / pieceLen);
            int last = (int)(absEnd / pieceLen);
            for (int p = first; p <= last; p++) {
                if (!it->second.have_piece(lt::piece_index_t(p))) { continue; }
                int64_t ps = (int64_t)p * pieceLen;
                int64_t pe = ps + pieceLen - 1;
                int64_t lo = std::max<int64_t>(absStart, ps);
                int64_t hi = std::min<int64_t>(absEnd, pe);
                if (hi >= lo) { ready += (hi - lo + 1); }
            }
        } catch (...) {
            ready = 0;
        }
    });
    return ready;
}

+ (void)requestSaveResume:(NSString *)taskId {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    dispatch_async(gQueue, ^{
        try {
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) { return; }
            lt::torrent_handle handle = it->second;
            if (!handle.torrent_file()) { return; }
            handle.save_resume_data(lt::torrent_handle::save_info_dict);
            BTLog([NSString stringWithFormat:@"[BT] 已请求保存 resume %@", taskId]);
        } catch (...) {}
    });
}

+ (void)addRestoredTask:(NSString *)taskId magnet:(NSString *)magnet paused:(BOOL)paused {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    std::string uri = magnet ? magnet.UTF8String : "";
    BOOL shouldPause = paused;
    dispatch_async(gQueue, ^{
        if (!gSession) {
            BTLog(@"[BT] 恢复任务失败：session 未创建");
            return;
        }
        try {
            lt::error_code ec;
            lt::add_torrent_params atp;
            bool loaded = false;
            std::string resumePath = gSaveRoot + "/" + tid + "/resume.dat";
            {
                std::ifstream f(resumePath, std::ios::binary);
                if (f) {
                    std::vector<char> buf((std::istreambuf_iterator<char>(f)),
                                          std::istreambuf_iterator<char>());
                    if (!buf.empty()) {
                        lt::error_code rec;
                        atp = lt::read_resume_data(lt::span<char const>(buf), rec);
                        if (!rec) { loaded = true; }
                    }
                }
            }
            if (!loaded) {
                atp = lt::parse_magnet_uri(uri, ec);
                if (ec) {
                    BTLog([NSString stringWithFormat:@"[BT] 恢复任务 parse 失败: %s", ec.message().c_str()]);
                    return;
                }
            } else {
                // 补上磁力里的 tracker（若 resume 里没有）
                lt::error_code mec;
                auto matp = lt::parse_magnet_uri(uri, mec);
                if (!mec && atp.trackers.empty()) { atp.trackers = matp.trackers; }
            }
            // 恢复暂停状态：手动暂停的任务必须清 auto_managed（否则会被队列自动恢复）
            if (shouldPause) {
                atp.flags &= ~lt::torrent_flags::auto_managed;
                atp.flags |= lt::torrent_flags::paused;
                gUserPaused.insert(tid);
            } else {
                atp.flags &= ~lt::torrent_flags::paused;
                atp.flags |= lt::torrent_flags::auto_managed;
                gUserPaused.erase(tid);
            }
            atp.save_path = gSaveRoot + "/" + tid;
            ::mkdir(atp.save_path.c_str(), 0755);
            gPending.push_back(std::make_pair(tid, atp.info_hashes));
            gSession->async_add_torrent(atp);
            BTLog([NSString stringWithFormat:@"[BT] 恢复任务 %@（%@%@）",
                   taskId, loaded ? @"resume" : @"magnet", shouldPause ? @"，保持暂停" : @""]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] 恢复任务异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] 恢复任务未知异常");
        }
    });
}

+ (void)setPaused:(NSString *)taskId paused:(BOOL)paused {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    BOOL shouldPause = paused;
    dispatch_async(gQueue, ^{
        try {
            if (shouldPause) {
                gUserPaused.insert(tid);
            } else {
                gUserPaused.erase(tid);
            }
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) {
                BTLog([NSString stringWithFormat:@"[BT] %@意图已记录（等待句柄绑定）%@",
                       shouldPause ? @"暂停" : @"继续", taskId]);
                return;
            }
            lt::torrent_handle handle = it->second;
            if (shouldPause) {
                // 强制停止：必须清 auto_managed，否则 libtorrent 的队列管理器会自动恢复它
                handle.unset_flags(lt::torrent_flags::auto_managed);
                handle.pause();
            } else {
                // 恢复自动管理并继续
                handle.set_flags(lt::torrent_flags::auto_managed);
                handle.resume();
            }
            BTLog([NSString stringWithFormat:@"[BT] %@任务 %@",
                   shouldPause ? @"暂停" : @"继续", taskId]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] setPaused 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (void)retryTask:(NSString *)taskId {
    bt_ensure_queue();
    std::string tid = taskId ? taskId.UTF8String : "";
    dispatch_async(gQueue, ^{
        try {
            auto it = gHandles.find(tid);
            if (it == gHandles.end() || !it->second.is_valid()) { return; }
            lt::torrent_handle handle = it->second;
            handle.force_reannounce();
            handle.force_dht_announce();
            BTLog([NSString stringWithFormat:@"[BT] 重试任务（重新通告 tracker/DHT）%@", taskId]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] retryTask 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (void)pauseAllForBackground {
    bt_ensure_queue();
    dispatch_async(gQueue, ^{
        try {
            for (auto &pair : gHandles) {
                lt::torrent_handle &h = pair.second;
                if (!h.is_valid()) { continue; }
                if (h.is_paused()) { continue; }                 // 已是暂停（用户手动）的不动
                if (gUserPaused.count(pair.first)) { continue; }
                h.unset_flags(lt::torrent_flags::auto_managed);
                h.pause();
                gBackgroundPaused.insert(pair.first);
            }
            BTLog([NSString stringWithFormat:@"[BT] 退后台：已暂停 %lu 个运行中任务",
                   (unsigned long)gBackgroundPaused.size()]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] pauseAll 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (void)resumeAllFromBackground {
    bt_ensure_queue();
    dispatch_async(gQueue, ^{
        try {
            size_t resumed = 0;
            for (const std::string &tid : gBackgroundPaused) {
                auto it = gHandles.find(tid);
                if (it == gHandles.end() || !it->second.is_valid()) { continue; }
                if (gUserPaused.count(tid)) { continue; }
                lt::torrent_handle handle = it->second;
                handle.set_flags(lt::torrent_flags::auto_managed);
                handle.resume();
                resumed++;
            }
            gBackgroundPaused.clear();
            BTLog([NSString stringWithFormat:@"[BT] 回前台：已恢复 %lu 个任务", (unsigned long)resumed]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] resumeAll 异常: %s", e.what()]);
        } catch (...) {}
    });
}

+ (void)applyRuntimeSettings {
    bt_ensure_queue();
    dispatch_async(gQueue, ^{
        if (!gSession) { return; }
        try {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            BOOL useUTP = [ud objectForKey:@"bt.exp.utp"] ? [ud boolForKey:@"bt.exp.utp"] : NO;
            // 默认：优先但不强制（1）；用户显式保存的值优先
            NSInteger encMode = [ud objectForKey:@"bt.exp.encMode"] ? [ud integerForKey:@"bt.exp.encMode"] : 1;
            BOOL useUPnP = [ud objectForKey:@"bt.exp.upnp"] ? [ud boolForKey:@"bt.exp.upnp"] : YES;
            BOOL useDHT = [ud objectForKey:@"bt.exp.dht"] ? [ud boolForKey:@"bt.exp.dht"] : YES;
            BOOL useLSD = [ud objectForKey:@"bt.exp.lsd"] ? [ud boolForKey:@"bt.exp.lsd"] : NO;
            int connSpeed = (int)[ud integerForKey:@"bt.exp.connectionSpeed"];
            if (connSpeed <= 0) { connSpeed = 50; }
            int connLimit = (int)[ud integerForKey:@"bt.connectionsLimit"];
            if (connLimit <= 0) { connLimit = 200; }
            int maxActive = (int)[ud integerForKey:@"bt.maxActive"];
            if (maxActive <= 0) { maxActive = 1; }
            int peerTimeout = (int)[ud integerForKey:@"bt.exp.peerConnectTimeout"];
            if (peerTimeout <= 0) { peerTimeout = 15; }
            int handshakeTimeout = (int)[ud integerForKey:@"bt.exp.handshakeTimeout"];
            if (handshakeTimeout <= 0) { handshakeTimeout = 10; }
            int encPolicy = encMode == 1 ? lt::settings_pack::pe_enabled
                           : (encMode == 2 ? lt::settings_pack::pe_disabled : lt::settings_pack::pe_forced);
            lt::settings_pack sp;
            sp.set_int(lt::settings_pack::connections_limit, connLimit);
            sp.set_int(lt::settings_pack::connection_speed, connSpeed);
            sp.set_int(lt::settings_pack::active_downloads, maxActive);
            sp.set_int(lt::settings_pack::active_seeds, maxActive);
            sp.set_int(lt::settings_pack::active_limit, std::max(4, maxActive * 2));
            sp.set_bool(lt::settings_pack::enable_outgoing_utp, useUTP);
            sp.set_bool(lt::settings_pack::enable_incoming_utp, useUTP);
            sp.set_int(lt::settings_pack::out_enc_policy, encPolicy);
            sp.set_int(lt::settings_pack::in_enc_policy, encPolicy);
            sp.set_bool(lt::settings_pack::enable_upnp, useUPnP);
            sp.set_bool(lt::settings_pack::enable_natpmp, useUPnP);
            sp.set_bool(lt::settings_pack::enable_dht, useDHT);
            sp.set_bool(lt::settings_pack::enable_lsd, useLSD);
            sp.set_int(lt::settings_pack::peer_connect_timeout, peerTimeout);
            sp.set_int(lt::settings_pack::handshake_timeout, handshakeTimeout);
            gSession->apply_settings(sp);
            int maxPeers = (int)[ud integerForKey:@"bt.exp.maxPeers"];
            // maxPeers<=0（默认）：set_max_connections(-1) 恢复 libtorrent 默认（不限，受全局上限约束）
            for (auto &pair : gHandles) {
                if (pair.second.is_valid()) {
                    pair.second.set_max_connections(maxPeers > 0 ? maxPeers : -1);
                }
            }
            BTLog([NSString stringWithFormat:@"[BT] 应用运行时设置：连接上限=%d 连接速率=%d 并发任务=%d uTP=%@ 加密=%ld UPnP=%@ DHT=%@ LSD=%@ 每任务peer上限=%d peer连接超时=%ds 握手超时=%ds（监听端口改动需重启 App）",
                   connLimit, connSpeed, maxActive, useUTP ? @"开" : @"关", (long)encMode,
                   useUPnP ? @"开" : @"关", useDHT ? @"开" : @"关", useLSD ? @"开" : @"关",
                   maxPeers, peerTimeout, handshakeTimeout]);
        } catch (...) {}
    });
}

@end
