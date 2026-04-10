function result = test(task_set, power, cpu_freq, ...
                         num_local, num_edge, num_cloud, simulation_time, channel)

    % ===== 狀態標籤 =====
    % 0=未處理(含新任務/等資源)；1=丟棄；2=等 e2c；3=執行完畢
    STATE_DROP = 1; STATE_WAIT = 2; STATE_DONE = 3;

    % ===== 初始化 =====
    current_time = 0;
    last_time    = 0;
    total_energy = 0;
    total_score  = 0;
    success      = 0;
    num_tasks    = length(task_set);

    label    = zeros(1, num_tasks, 'double');   % 任務狀態標籤
    finished = false(1, num_tasks);             % 完成或丟棄 → 不再競爭

    % 可用運算資源
    release.local = cell(1, num_local);   available.local = zeros(1, num_local);
    for i = 1:num_local
        release.local{i}   = struct('id', {}, 'duration', {}, 'required_freq', {});
        available.local(i) = cpu_freq.local;
    end
    release.edge = cell(1, num_edge);     available.edge  = zeros(1, num_edge);
    for i = 1:num_edge
        release.edge{i}    = struct('id', {}, 'duration', {}, 'required_freq', {});
        available.edge(i)  = cpu_freq.edge;
    end
    release.cloud = cell(1, num_cloud);   available.cloud = zeros(1, num_cloud);
    for i = 1:num_cloud
        release.cloud{i}   = struct('id', {}, 'duration', {}, 'required_freq', {});
        available.cloud(i) = cpu_freq.cloud;
    end

    % 通道資源（本地->Edge 為逐 local；Edge->Cloud 為 pool）
    chan_available.local = repmat(channel.local, 1, num_local);   % l2e per-source
    chan_available.e2c   = channel.edge * num_edge;               % e2c pool

    % 通道釋放佇列
    chan_release.local = cell(1, num_local);
    for i = 1:num_local
        chan_release.local{i} = struct('duration', [], 'task_idx', []);
    end
    chan_release.e2c = struct('duration', [], 'task_idx', []);

    % 等 e2c 佇列
    waiting_cloud = struct('task_idx', [], 'cloud_dev', [], 'enqueue_at', []);

    % 門檻備份
    for i = 1:num_tasks
        task_set(i).threshold_orig = task_set(i).threshold;
    end

    % ===== 主迴圈 =====
    while current_time < simulation_time
        elapsed = current_time - last_time;

        % 運算/通道釋放
        [release, available] = release_update(release, available, elapsed);
        [chan_release, chan_available] = channel_release_update(chan_release, chan_available, elapsed);

        % 先處理 waiting_cloud（有 e2c 時盡量排進 cloud）
        [waiting_cloud, scheduled_ids, energy_list, ...
         available, release, chan_available, chan_release] = ...
            drain_waiting_cloud(waiting_cloud, task_set, available, release, ...
                                chan_available, chan_release, power, current_time, simulation_time);

        % 標記 waiting 成功（在 drain 內已排進 cloud）
        for k = 1:numel(scheduled_ids)
            s = scheduled_ids(k);
            if finished(s), continue; end
            finished(s)   = true;
            label(s)      = STATE_DONE;
            total_energy  = total_energy + energy_list(k);
            total_score   = total_score  + task_set(s).size;
            success       = success + 1;
        end

        % === 只做「threshold 遞減」的逾時判定（沒有即時判死）===
        active_idx = find(~finished & [task_set.arrival_time] < current_time);
        for i = 1:length(active_idx)
            idx = active_idx(i);
            task_set(idx).threshold = task_set(idx).threshold - elapsed;
            if task_set(idx).threshold <= 0
                finished(idx) = true;
                if label(idx) ~= STATE_DONE
                    label(idx) = STATE_DROP;
                    % fprintf('[t=%.6f] DROP id=%d reason=deadline_expired\n', current_time, idx);
                end
            end
        end

        % 可執行集合（排除：已完成/丟棄/正在等 e2c）
        waiting_ids = waiting_cloud.task_idx(:).';
        mask_runnable = ~finished & ([task_set.arrival_time] <= current_time) ...
                        & ~ismember(1:num_tasks, waiting_ids);
        runnable_idx = find(mask_runnable);

        % 無任務可執行 → 推進時間（只靠釋放與到達）
        if isempty(runnable_idx)
            last_time = current_time;
            next_rel  = find_next_release_time_with_channels(release, chan_release, current_time, task_set);
            current_time = min([next_rel, simulation_time]);
            continue;
        end

        % 視窗剩餘時間
        time_budget = max(0, simulation_time - current_time);

        % 預先清空本輪選擇
        selected = false(1, num_tasks);

        % =========================
        % 1) Local：greedy（size 大到小塞進各 local）
        % =========================
        for d = 1:num_local
            % 候選：在該 source 的任務
            loc_idx = runnable_idx([task_set(runnable_idx).source] == d);
            if isempty(loc_idx), continue; end

            thr      = [task_set(loc_idx).threshold];
            eff_exec = min(thr, time_budget);     % base_delay=0
            feas     = eff_exec > 0;
            loc_idx  = loc_idx(feas);
            if isempty(loc_idx), continue; end

            % 依 size 由大到小
            [~, ord] = sort([task_set(loc_idx).size], 'descend');
            loc_idx  = loc_idx(ord);

            % greedy 塞滿 CPU
            rem_cap = available.local(d);
            for s = loc_idx
                if selected(s), continue; end
                eff_exec_s = min(task_set(s).threshold, time_budget);
                req_freq   = task_set(s).size / eff_exec_s;
                if req_freq <= rem_cap
                    selected(s) = true;
                    task_set(s).assigned_layer = "local";
                    task_set(s).assigned_dev   = d;
                    rem_cap = rem_cap - req_freq;
                end
            end
        end

        % =========================
        % 2) Edge：greedy（size 大到小），需有 l2e
        % =========================
        rem_idx = runnable_idx(~selected(runnable_idx));

        % 若全部 l2e = 0，則本輪不考慮 edge / cloud
        if any(chan_available.local > 0) && ~isempty(rem_idx)
            % 依 edge device「空閒比例」排序（可與 prop 一致）
            % [~, edge_order] = sort(available.edge ./ cpu_freq.edge, 'descend');

            for e = 1:num_edge
                % e = edge_order(k);
                % 為此 edge 重新計算候選（未被選、可在 edge 可行、且對應 source 有 l2e）
                rem_idx = runnable_idx(~selected(runnable_idx));
                if isempty(rem_idx), break; end

                thr       = [task_set(rem_idx).threshold];
                eff_execE = min(thr, time_budget) - [task_set(rem_idx).delay_edge];
                feas_time = eff_execE > 0;
                rem_idx   = rem_idx(feas_time);
                if isempty(rem_idx), continue; end

                % 僅保留 l2e 可用的任務
                srcs = [task_set(rem_idx).source];
                has_l2e = arrayfun(@(s) s>=1 && s<=numel(chan_available.local) && (chan_available.local(s)>0), srcs);
                rem_idx = rem_idx(has_l2e);
                if isempty(rem_idx), continue; end

                % 依 size 大到小
                [~, ord] = sort([task_set(rem_idx).size], 'descend');
                cand = rem_idx(ord);

                rem_cap = available.edge(e);
                for s = cand
                    if selected(s), continue; end
                    eff_exec_s = min(task_set(s).threshold, time_budget) - task_set(s).delay_edge;
                    if eff_exec_s <= 0, continue; end
                    req_freq = task_set(s).size / eff_exec_s;
                    if req_freq > rem_cap, continue; end

                    % 先拿 l2e
                    src = task_set(s).source;
                    [ok, chan_available, chan_release] = ...
                        try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge);
                    if ~ok, continue; end

                    selected(s) = true;
                    task_set(s).assigned_layer = "edge";
                    task_set(s).assigned_dev   = e;
                    rem_cap = rem_cap - req_freq;
                end
            end
        end

        % =========================
        % 3) Cloud：greedy（size 大到小），需 l2e；e2c 有→直接上雲，無→先等 e2c
        % =========================
        rem_idx = runnable_idx(~selected(runnable_idx));

        if any(chan_available.local > 0) && ~isempty(rem_idx)
            % 依 cloud device「空閒比例」排序
            % [~, cloud_order] = sort(available.cloud ./ cpu_freq.cloud, 'descend');

            for c = 1:num_cloud
                % c = cloud_order(k);
                rem_idx = runnable_idx(~selected(runnable_idx));
                if isempty(rem_idx), break; end

                thr       = [task_set(rem_idx).threshold];
                eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
                feas_time = eff_execC > 0;
                rem_idx   = rem_idx(feas_time);
                if isempty(rem_idx), continue; end

                % 僅保留 l2e 可用的任務
                srcs = [task_set(rem_idx).source];
                has_l2e = arrayfun(@(s) s>=1 && s<=numel(chan_available.local) && (chan_available.local(s)>0), srcs);
                rem_idx = rem_idx(has_l2e);
                if isempty(rem_idx), continue; end

                % 依 size 大到小
                [~, ord] = sort([task_set(rem_idx).size], 'descend');
                cand = rem_idx(ord);

                rem_cap = available.cloud(c);

                % --- (A) e2c 有量：同步拿 l2e + e2c，直接上雲 ---
                if isinf(chan_available.e2c) || (chan_available.e2c > 0)
                    for s = cand
                        if selected(s), continue; end
                        eff_exec_s = min(task_set(s).threshold, time_budget) ...
                                   - task_set(s).delay_edge - task_set(s).delay_cloud;
                        if eff_exec_s <= 0, continue; end
                        req_freq = task_set(s).size / eff_exec_s;
                        if req_freq > rem_cap, continue; end

                        % 先拿 l2e
                        src = task_set(s).source;
                        [ok, chan_available, chan_release] = ...
                            try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge);
                        if ~ok, continue; end

                        % 再拿 e2c
                        if ~isinf(chan_available.e2c)
                            if chan_available.e2c <= 0, continue; end
                            chan_available.e2c = chan_available.e2c - 1;
                        end
                        % e2c 釋放排程
                        chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
                        if isfield(chan_release.e2c,'task_idx')
                            chan_release.e2c.task_idx(end+1) = s;
                        end

                        selected(s) = true;
                        task_set(s).assigned_layer = "cloud";
                        task_set(s).assigned_dev   = c;
                        task_set(s).waiting_e2c    = false;
                        rem_cap = rem_cap - req_freq;
                    end
                end

                % --- (B) e2c=0（有限）→ 先 l2e 入 waiting_cloud ---
                if (~isinf(chan_available.e2c)) && (chan_available.e2c <= 0)
                    for s = cand
                        if selected(s), continue; end
                        % 先檢查 cloud CPU（只檢查 CPU，不扣除，真正扣在 drain）
                        eff_exec_s = min(task_set(s).threshold, time_budget) ...
                                   - task_set(s).delay_edge - task_set(s).delay_cloud;
                        if eff_exec_s <= 0, continue; end
                        req_freq = task_set(s).size / eff_exec_s;
                        if req_freq > rem_cap, continue; end

                        % 需要 l2e 可用
                        src = task_set(s).source;
                        [ok, chan_available, chan_release] = ...
                            try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge);
                        if ~ok, continue; end

                        % 佇列等待 e2c
                        waiting_cloud = enqueue_waiting_cloud(waiting_cloud, s, c, current_time);
                        task_set(s).assigned_layer = "cloud";
                        task_set(s).assigned_dev   = c;
                        task_set(s).waiting_e2c    = true;
                        label(s) = STATE_WAIT;

                        % 注意：此路徑不立刻扣 cloud CPU；在 drain 時才扣
                        % 為避免重複選取，同樣標示 selected（但 step4 會跳過 waiting_e2c）
                        selected(s) = true;
                        % 不減 rem_cap，因為尚未占用 CPU；避免把 rem_cap 擠到 0 造成真正可進雲的任務被擋
                    end
                end
            end
        end

        % =========================
        % 4) 對「被選中且不在等 e2c」的任務，配置 CPU 並視為完成
        % =========================
        selected_idx = find(selected);
        selected_idx = selected_idx(~arrayfun( ...
            @(i) isfield(task_set(i),'waiting_e2c') && any(task_set(i).waiting_e2c), ...
            selected_idx));

        for k = 1:length(selected_idx)
            idx = selected_idx(k);
            if finished(idx), continue; end

            task = task_set(idx);
            [layer, dev, exec_time, energy, req_freq] = ...
                find_schedulable_slot(task, available, power, current_time, simulation_time);
            if isempty(layer), continue; end

            available.(layer)(dev) = available.(layer)(dev) - req_freq;
            if isempty(release.(layer){dev}) || ~isstruct(release.(layer){dev})
                release.(layer){dev} = struct('id', {}, 'duration', {}, 'required_freq', {});
            end
            release.(layer){dev}(end+1) = struct('id', idx, 'duration', exec_time, 'required_freq', req_freq);

            finished(idx) = true;
            label(idx)    = STATE_DONE;
            total_energy  = total_energy + energy;
            total_score   = total_score  + task.size;
            success       = success + 1;
        end

        % ===== 推進時間（只看釋放/到達）=====
        last_time = current_time;
        next_rel  = find_next_release_time_with_channels(release, chan_release, current_time, task_set);
        current_time = min([next_rel, simulation_time]);
    end

    % ===== 輸出 =====
    result.throughput = success / num_tasks;
    result.energy     = total_energy;
    result.score      = total_score;
    result.label      = label;
end
function [waiting_cloud, scheduled_ids, energy_list, ...
          available, release, chan_available, chan_release] = ...
    drain_waiting_cloud(waiting_cloud, task_set, available, release, ...
                        chan_available, chan_release, power, now, simulation_time)

    scheduled_ids = [];
    energy_list   = [];

    if isempty(waiting_cloud.task_idx), return; end

    keep_mask   = true(1, numel(waiting_cloud.task_idx));
    time_budget = max(0, simulation_time - now);

    for q = 1:numel(waiting_cloud.task_idx)
        s = waiting_cloud.task_idx(q);
        c = waiting_cloud.cloud_dev(q);
        if s<1 || s>numel(task_set), continue; end

        % e2c 不可用 → 繼續等
        if ~(isinf(chan_available.e2c) || (chan_available.e2c > 0))
            continue;
        end

        % 在 edge 等 e2c：只扣 cloud delay
        eff_exec = min(task_set(s).threshold, time_budget) - task_set(s).delay_cloud;
        if eff_exec <= 0
            % 不即時 DROP；讓主迴圈的 threshold 倒數自然丟棄
            continue;
        end

        % 檢查 cloud CPU
        req_freq = task_set(s).size / eff_exec;
        if available.cloud(c) < req_freq
            continue; % 現在放不下，等下輪
        end

        % 取得 e2c（如果不是無限）
        if ~isinf(chan_available.e2c)
            chan_available.e2c = chan_available.e2c - 1;
        end
        % e2c 釋放排程
        chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
        if isfield(chan_release.e2c,'task_idx')
            chan_release.e2c.task_idx(end+1) = s;
        end

        % 佔用雲端 CPU
        available.cloud(c) = available.cloud(c) - req_freq;
        if isempty(release.cloud{c}) || ~isstruct(release.cloud{c})
            release.cloud{c} = struct('id', {}, 'duration', {}, 'required_freq', {});
        end
        release.cloud{c}(end+1) = struct('id', s, 'duration', eff_exec, 'required_freq', req_freq);

        % 能耗（compute + 傳輸）
        energy_list(end+1) = eff_exec * power.idle + task_set(s).delay_cloud * power.transmit; %#ok<AGROW>

        % 從 waiting 佇列移除
        keep_mask(q) = false;
        scheduled_ids(end+1) = s;
    end

    waiting_cloud.task_idx   = waiting_cloud.task_idx(keep_mask);
    waiting_cloud.cloud_dev  = waiting_cloud.cloud_dev(keep_mask);
    waiting_cloud.enqueue_at = waiting_cloud.enqueue_at(keep_mask);
end
function [success, chan_available, chan_release] = try_acquire_l2e_channel(src, chan_available, chan_release, delay_edge)
    success = false;
    if src < 1 || src > numel(chan_available.local), return; end
    if chan_available.local(src) <= 0, return; end

    chan_available.local(src) = chan_available.local(src) - 1;

    rec = chan_release.local{src};
    if ~isstruct(rec) || ~isfield(rec,'duration') || ~isfield(rec,'task_idx')
        rec = struct('duration', [], 'task_idx', []);
    end
    rec.duration(end+1) = delay_edge;
    rec.task_idx(end+1) = src;

    chan_release.local{src} = rec;
    success = true;
end
function [layer, dev, exec_time, energy, req_freq] = find_schedulable_slot(task, available, power, now, simulation_time)
    layer = ''; dev = 0; exec_time = []; energy = []; req_freq = [];

    if ~isfield(task, 'assigned_layer') || isempty(task.assigned_layer)
        fprintf("未分配\n"); return;
    end

    time_budget = max(0, simulation_time - now);

    layer = task.assigned_layer;
    dev   = task.assigned_dev;

    switch layer
        case 'local'
            base_delay = 0;                                  pwr = power.local;
        case 'edge'
            base_delay = task.delay_edge;                    pwr = power.idle;
        case 'cloud'
            base_delay = task.delay_edge + task.delay_cloud; pwr = power.idle;
        otherwise
            return;
    end

    remain_time = min(task.threshold, time_budget) - base_delay;
    if remain_time <= 0, fprintf("可用運算時間<=0\n"); return; end

    req_freq = task.size / remain_time;
    if available.(layer)(dev) < req_freq, fprintf("資源不足\n"); return; end

    exec_time = remain_time;
    energy    = remain_time * pwr + base_delay * power.transmit;
end
function next_t = find_next_release_time_with_channels(release, chan_release, now, task_set)
    EPS = 1e-12; min_t = inf;

    % CPU 釋放
    layers = fieldnames(release);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = release.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            try durs = [jobs.duration]; catch, continue; end
            durs = durs(durs > EPS); if isempty(durs), continue; end
            cand = now + min(durs); if cand < min_t, min_t = cand; end
        end
    end

    % l2e 釋放
    if isfield(chan_release, 'local') && ~isempty(chan_release.local)
        for dev = 1:numel(chan_release.local)
            rec = chan_release.local{dev};
            if ~isstruct(rec) || ~isfield(rec, 'duration') || isempty(rec.duration), continue; end
            durs = rec.duration; durs = durs(durs > EPS);
            if isempty(durs), continue; end
            cand = now + min(durs); if cand < min_t, min_t = cand; end
        end
    end

    % e2c 釋放
    if isfield(chan_release, 'e2c') && isstruct(chan_release.e2c) ...
            && isfield(chan_release.e2c, 'duration') && ~isempty(chan_release.e2c.duration)
        durs = chan_release.e2c.duration; durs = durs(durs > EPS);
        if ~isempty(durs)
            cand = now + min(durs); if cand < min_t, min_t = cand; end
        end
    end

    % 未來到達
    if ~isempty(task_set)
        arrs = [task_set.arrival_time]; arrs = arrs(arrs > now + EPS);
        if ~isempty(arrs)
            cand = min(arrs); if cand < min_t, min_t = cand; end
        end
    end

    next_t = min_t;
end
function [release, available] = release_update(release, available, elapsed)
    layers = fieldnames(release);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = release.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            for j = 1:numel(jobs)
                jobs(j).duration = jobs(j).duration - elapsed;
            end
            done_mask = [jobs.duration] <= 0;
            % 任務完成，返回資源
            if any(done_mask)
                released_freq = sum([jobs(done_mask).required_freq]);
                available.(ly)(dev) = available.(ly)(dev) + released_freq;
                jobs = jobs(~done_mask);
            end
            release.(ly){dev} = jobs;
        end
    end
end
function waiting_cloud = enqueue_waiting_cloud(waiting_cloud, task_idx, assigned_cloud_dev, enqueue_time)
    waiting_cloud.task_idx(end+1)   = task_idx;
    waiting_cloud.cloud_dev(end+1)  = assigned_cloud_dev;
    waiting_cloud.enqueue_at(end+1) = enqueue_time;
end