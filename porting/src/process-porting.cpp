//
//  process-porting.cpp
//  scrcpy-mobile
//
//  Created by Ethan on 2022/3/19.
//

#include "process-porting.hpp"

#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

extern "C" {
#include "adb_public.h"
int adb_commandline_porting_safe(char **output_buffer,
                                 size_t *output_buffer_size,
                                 int argc,
                                 const char **argv);
}

static inline int array_len(const char *const arr[]) {
    int len = 0;
    while (arr != nullptr && arr[len] != nullptr) { len++; }
    return len;
}

// Compute the largest prefix length of `data` (of length `len`) consisting of
// complete, valid UTF-8 sequences so multi-byte characters are never split.
static size_t valid_utf8_prefix_len(const char *data, size_t len) {
    if (!data || len == 0) {
        return 0;
    }
    size_t i = 0;
    while (i < len) {
        unsigned char c = static_cast<unsigned char>(data[i]);
        size_t seq_len = 0;
        if (c < 0x80) {
            seq_len = 1;
        } else if ((c & 0xE0) == 0xC0 && c >= 0xC2) {
            seq_len = 2;
        } else if ((c & 0xF0) == 0xE0) {
            seq_len = 3;
        } else if ((c & 0xF8) == 0xF0 && c <= 0xF4) {
            seq_len = 4;
        } else {
            break;
        }

        if (i + seq_len > len) {
            break;
        }

        bool valid_cont = true;
        for (size_t j = 1; j < seq_len; ++j) {
            unsigned char cc = static_cast<unsigned char>(data[i + j]);
            if ((cc & 0xC0) != 0x80) {
                valid_cont = false;
                break;
            }
        }
        if (!valid_cont) {
            break;
        }
        i += seq_len;
    }
    return i;
}

struct ScProcessState {
    std::mutex mu;
    std::condition_variable cv;
    bool finished = false;
    bool success = false;
    std::string result;
};

static std::mutex g_proc_map_mutex;
static std::map<pid_t, std::shared_ptr<ScProcessState>> g_proc_map;
static std::atomic<pid_t> g_next_pid{1};

static std::mutex g_last_output_mutex;
static std::string g_last_output;
// Stable buffer handed back to C/Swift callers of scrcpy_process_get_last_output().
static std::string g_last_output_snapshot;

static std::shared_ptr<ScProcessState> get_process_state(pid_t pid) {
    std::lock_guard<std::mutex> lock(g_proc_map_mutex);
    auto it = g_proc_map.find(pid);
    if (it == g_proc_map.end()) {
        return nullptr;
    }
    return it->second;
}

static void prune_finished_processes_locked() {
    // Keep the table bounded to prevent unbounded growth across long sessions.
    constexpr size_t kMaxRetainedEntries = 128;
    if (g_proc_map.size() <= kMaxRetainedEntries) {
        return;
    }
    for (auto it = g_proc_map.begin(); it != g_proc_map.end() && g_proc_map.size() > kMaxRetainedEntries; ) {
        bool is_finished = false;
        {
            std::lock_guard<std::mutex> slock(it->second->mu);
            is_finished = it->second->finished;
        }
        if (is_finished) {
            it = g_proc_map.erase(it);
        } else {
            ++it;
        }
    }
}

static void adb_process_thread_func(std::shared_ptr<ScProcessState> state,
                                    pid_t pid,
                                    std::string thread_name,
                                    std::vector<std::string> adb_args) {
    printf("> thread: pid=%d, name=%s started.\n", pid, thread_name.c_str());

    std::vector<const char *> argv;
    argv.reserve(adb_args.size());
    std::string command;
    for (const auto &arg : adb_args) {
        argv.push_back(arg.c_str());
        command.push_back(' ');
        command.append(arg);
    }
    printf("> adb%s\n", command.c_str());

    if (argv.size() > 5 && strcmp(argv[4], "app_process") == 0) {
        printf("> scrcpy-server app_process started\n");
    }

#ifdef __APPLE__
    pthread_setname_np(thread_name.c_str());
#else
    pthread_setname_np(pthread_self(), thread_name.c_str());
#endif

    // Initialize result to nullptr so adb_commandline_porting_safe can populate
    // caught std::exception messages cleanly and we never leak a dummy strdup("").
    bool success = false;
    char *result = nullptr;
    size_t output_size = 0;

    int ret_code = adb_commandline_porting_safe(
        &result, &output_size, static_cast<int>(argv.size()), argv.data());
    success = (ret_code == 0);

    std::string result_str;
    if (result != nullptr) {
        size_t len = (output_size > 0) ? strnlen(result, output_size) : strlen(result);
        result_str.assign(result, len);
        free(result);
        result = nullptr;
    }

    if (!success) {
        printf("> commandline_thread failed with output:\n%s", result_str.c_str());
    }

    printf("> pid=%d, success=%s\n", pid, success ? "true" : "false");

    size_t valid_len = valid_utf8_prefix_len(result_str.data(), result_str.size());
    {
        std::lock_guard<std::mutex> olock(g_last_output_mutex);
        if (valid_len > 0) {
            g_last_output.assign(result_str.data(), valid_len);
        } else {
            g_last_output.clear();
        }
    }
    if (valid_len > 0) {
        printf("> result:\n%.*s\n", static_cast<int>(valid_len), result_str.data());
    } else {
        printf("> result:\n(empty)\n");
    }

    {
        std::lock_guard<std::mutex> slock(state->mu);
        state->success = success;
        state->result = std::move(result_str);
        state->finished = true;
    }
    state->cv.notify_all();
}

int
sc_process_execute_p(const char *const argv[], sc_pid *pid, unsigned flags,
                     int *pin, int *pout, int *perr) {
    (void)flags;
    (void)pin;
    (void)perr;

    // Generate a monotonically increasing fake pid (avoids birthday-paradox collisions)
    pid_t new_pid = g_next_pid.fetch_add(1, std::memory_order_relaxed);
    if (new_pid <= 0) {
        g_next_pid.store(1, std::memory_order_relaxed);
        new_pid = g_next_pid.fetch_add(1, std::memory_order_relaxed);
    }
    *pid = new_pid;

    // Do not leak a real kernel pipe FD pair: sc_pipe_read_all_intr reads directly
    // from ScProcessState indexed by `pid`, not from the pipe descriptor.
    if (pout != nullptr) {
        *pout = -1;
    }

    // Copy adb arguments (starting after argv[0] = "adb") into owned std::vector<std::string>
    int len = array_len(argv);
    std::vector<std::string> adb_args;
    if (len > 1) {
        adb_args.reserve(static_cast<size_t>(len - 1));
        for (int i = 1; i < len; i++) {
            adb_args.emplace_back(argv[i] ? argv[i] : "");
        }
    }

    std::string thread_name = "adb-command-" + std::to_string(new_pid);
    auto state = std::make_shared<ScProcessState>();

    // Register state BEFORE launching the thread so fast-exiting commands can never
    // race with map insertion or leave orphaned entries.
    {
        std::lock_guard<std::mutex> lock(g_proc_map_mutex);
        prune_finished_processes_locked();
        g_proc_map[new_pid] = state;
    }

    std::thread worker(adb_process_thread_func,
                       state,
                       new_pid,
                       std::move(thread_name),
                       std::move(adb_args));
    worker.detach();

    return 0;
}

ssize_t
sc_pipe_read_all_intr(struct sc_intr *intr, sc_pid pid, sc_pipe pipe,
                      char *data, size_t len) {
    (void)intr;
    (void)pipe;

    sc_process_wait(pid, false);
    auto state = get_process_state(pid);
    if (!state || !data || len == 0) {
        return 0;
    }

    std::string output;
    {
        std::lock_guard<std::mutex> slock(state->mu);
        output = state->result;
    }

    // Bounded copy: never overflow caller's `data` buffer of capacity `len`.
    size_t copy_len = std::min(output.size(), len);
    if (copy_len > 0) {
        memcpy(data, output.data(), copy_len);
    }
    if (copy_len < len) {
        data[copy_len] = '\0';
    }
    return static_cast<ssize_t>(copy_len);
}

sc_exit_code
sc_process_wait(pid_t pid, bool close) {
    auto state = get_process_state(pid);
    if (!state) {
        return 1;
    }

    bool ok = false;
    {
        std::unique_lock<std::mutex> slock(state->mu);
        state->cv.wait(slock, [&state]() { return state->finished; });
        ok = state->success;
    }

    printf("> wait pid=%d, result=%s\n", pid, ok ? "true" : "false");

    if (close) {
        std::lock_guard<std::mutex> lock(g_proc_map_mutex);
        g_proc_map.erase(pid);
    }

    return ok ? 0 : 1;
}

bool
sc_process_terminate(pid_t pid) {
    std::shared_ptr<ScProcessState> state;
    {
        std::lock_guard<std::mutex> lock(g_proc_map_mutex);
        auto it = g_proc_map.find(pid);
        if (it == g_proc_map.end()) {
            return true;
        }
        state = it->second;
        g_proc_map.erase(it);
    }

    printf("> sc_process_terminate, thread pid: %d\n", pid);
    {
        std::lock_guard<std::mutex> slock(state->mu);
        state->finished = true;
    }
    state->cv.notify_all();
    return true;
}

const char *
scrcpy_process_get_last_output() {
    std::lock_guard<std::mutex> olock(g_last_output_mutex);
    g_last_output_snapshot = g_last_output;
    return g_last_output_snapshot.c_str();
}
