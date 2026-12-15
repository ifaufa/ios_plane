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

#include <cstdlib>
#include <stdlib.h>
#include <exception>
#include <map>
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
static dispatch_queue_t gQueue = nullptr;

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
                if (auto *a = lt::alert_cast<lt::add_torrent_alert>(al)) {
                    if (a->error) {
                        BTLog([NSString stringWithFormat:@"[BT] add_torrent 错误: %s",
                               a->error.message().c_str()]);
                    } else if (bt_task_for_handle(a->handle).empty()) {
                        // 按 info_hash 匹配 pending
                        for (auto it = gPending.begin(); it != gPending.end(); ++it) {
                            if (a->handle.info_hashes() == it->second) {
                                gHandles[it->first] = a->handle;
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

                // 每 5 秒输出一次连接健康诊断
                auto healthTime = gLastHealthAt.find(taskId);
                if (healthTime == gLastHealthAt.end() || now - healthTime->second >= 5.0) {
                    gLastHealthAt[taskId] = now;
                    try {
                        std::vector<lt::peer_info> peers;
                        handle.get_peer_info(peers);
                        int total = (int)peers.size();
                        int connecting = 0, handshaking = 0, seeds = 0, choked = 0, unchoked = 0, utp = 0;
                        long long downSum = 0;
                        for (const auto &p : peers) {
                            if (p.flags & lt::peer_info::connecting) { connecting++; continue; }
                            if (p.flags & lt::peer_info::handshake) { handshaking++; continue; }
                            if (p.flags & lt::peer_info::seed) { seeds++; }
                            if (p.flags & lt::peer_info::remote_choked) { choked++; } else { unchoked++; }
                            if (p.flags & lt::peer_info::utp_socket) { utp++; }
                            downSum += p.down_speed;
                        }
                        BTLog([NSString stringWithFormat:
                               @"[BT] 连接健康 taskId=%@ 总=%d 连接中=%d 握手=%d 已连=%d 种子=%d 被choke=%d 未choke=%d uTP=%d 下行=%lldKB/s",
                               tid, total, connecting, handshaking,
                               total - connecting - handshaking, seeds, choked, unchoked, utp, downSum / 1024]);
                    } catch (...) {
                        BTLog([NSString stringWithFormat:@"[BT] 连接健康 读取失败 taskId=%@", tid]);
                    }
                }
                NSString *errText = @"";
                if (st.errc) {
                    errText = [NSString stringWithUTF8String:st.errc.message().c_str()] ?: @"error";
                }
                NSDictionary *dict = @{
                    @"name": name,
                    @"hasMetadata": @(st.has_metadata),
                    @"state": @((int)st.state),
                    @"total": @((long long)st.total_wanted),
                    @"downloaded": @((long long)st.total_wanted_done),
                    @"peers": @(st.num_peers),
                    @"rate": @((long long)st.download_rate),
                    @"error": errText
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
            // 第 2 轮速度优化：
            //   · 只走 TCP（关闭 uTP）
            //   · 固定端口 6881 + 打开 UPnP/NAT-PMP，争取入站连接
            //   · 强制协议加密（避开明文 BT 被网络限速/DPI 干扰）
            //   · 连接参数回到保守值，避免瞬时半开连接冲击 NAT
            const int listenPort = 6881;
            sp.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + std::to_string(listenPort));
            BTLog([NSString stringWithFormat:@"[BT] 使用监听端口 %d", listenPort]);
            sp.set_bool(lt::settings_pack::enable_dht, true);
            sp.set_bool(lt::settings_pack::enable_lsd, false);
            sp.set_bool(lt::settings_pack::enable_upnp, true);
            sp.set_bool(lt::settings_pack::enable_natpmp, true);
            sp.set_bool(lt::settings_pack::enable_outgoing_utp, false);
            sp.set_bool(lt::settings_pack::enable_incoming_utp, false);
            sp.set_int(lt::settings_pack::out_enc_policy, lt::settings_pack::pe_forced);
            sp.set_int(lt::settings_pack::in_enc_policy, lt::settings_pack::pe_forced);
            sp.set_bool(lt::settings_pack::announce_to_all_trackers, true);
            sp.set_bool(lt::settings_pack::announce_to_all_tiers, true);
            sp.set_int(lt::settings_pack::connections_limit, 200);
            sp.set_int(lt::settings_pack::connection_speed, 30);
            sp.set_int(lt::settings_pack::active_downloads, 3);
            sp.set_int(lt::settings_pack::active_seeds, 2);
            sp.set_int(lt::settings_pack::active_limit, 8);
            sp.set_int(lt::settings_pack::peer_connect_timeout, 15);
            sp.set_int(lt::settings_pack::handshake_timeout, 10);
            BTLog(@"[BT] 配置：TCP-only、固定端口 6881、UPnP/NAT-PMP 开、强制加密");
            gSession = new lt::session(sp);
            BTLog(@"[BT] session 已创建（TCP+DHT，随机端口）");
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
            auto it = gHandles.find(tid);
            if (it != gHandles.end() && gSession) {
                gSession->remove_torrent(it->second);
                gHandles.erase(it);
            }
            for (auto iter = gPending.begin(); iter != gPending.end(); ++iter) {
                if (iter->first == tid) { gPending.erase(iter); break; }
            }
            BTLog([NSString stringWithFormat:@"[BT] 移除任务 %@", taskId]);
        } catch (std::exception const &e) {
            BTLog([NSString stringWithFormat:@"[BT] remove 异常: %s", e.what()]);
        } catch (...) {
            BTLog(@"[BT] remove 未知异常");
        }
    });
}

@end
