function result = prop(task_set, power, cpu_freq, ...
                       num_local, num_edge, num_cloud, simulation_time, channel, varargin)

    % ===== 參數 =====
    VERBOSE = false;
    if ~isempty(varargin)
        VERBOSE = logical(varargin{1});
    end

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

    label    = zeros(1, num_tasks, 'double');   % 任務狀態
    finished = false(1, num_tasks);             % 已完成/已計分/已丟棄

    % 層級編碼（0=無/未入帳；1=local；2=edge；3=cloud）
    layer_code = zeros(1, num_tasks, 'uint8');

    % 可用運算資源
    release.local = cell(1, num_local);   available.local = zeros(1, num_local);
    pending.local = cell(1, num_local);
    for i = 1:num_local
        release.local{i} = struct('id', {}, 'duration', {}, 'required_freq', {}, ...
                                  'energy_compute_rate', {}, 'transmit_delay_total', {});
        pending.local{i} = struct('id', {}, 'start_after', {}, 'duration', {}, 'required_freq', {}, ...
                                  'energy_compute_rate', {}, 'transmit_delay_total', {});
        available.local(i) = cpu_freq.local;
    end
    release.edge = cell(1, num_edge);     available.edge  = zeros(1, num_edge);
    pending.edge = cell(1, num_edge);
    for i = 1:num_edge
        release.edge{i} = struct('id', {}, 'duration', {}, 'required_freq', {}, ...
                                 'energy_compute_rate', {}, 'transmit_delay_total', {});
        pending.edge{i} = struct('id', {}, 'start_after', {}, 'duration', {}, 'required_freq', {}, ...
                                 'energy_compute_rate', {}, 'transmit_delay_total', {});
        available.edge(i)  = cpu_freq.edge;
    end
    release.cloud = cell(1, num_cloud);   available.cloud = zeros(1, num_cloud);
    pending.cloud = cell(1, num_cloud);
    for i = 1:num_cloud
        release.cloud{i} = struct('id', {}, 'duration', {}, 'required_freq', {}, ...
                                  'energy_compute_rate', {}, 'transmit_delay_total', {});
        pending.cloud{i} = struct('id', {}, 'start_after', {}, 'duration', {}, 'required_freq', {}, ...
                                  'energy_compute_rate', {}, 'transmit_delay_total', {});
        available.cloud(i) = cpu_freq.cloud;
    end

    % 通道資源（本地->Edge 為逐 local；Edge->Cloud 為 pool）
    chan_available.local = repmat(channel.local, 1, num_local);  % l2e per-source slot
    chan_available.e2c   = channel.edge * num_edge;              % e2c pool

    % 通道釋放佇列
    chan_release.local = cell(1, num_local);
    for i = 1:num_local
        chan_release.local{i} = struct('duration', [], 'task_idx', []);
    end
    chan_release.e2c = struct('duration', [], 'task_idx', []);

    % 等 e2c 佇列（資料已在 edge）
    waiting_cloud = struct('task_idx', [], 'cloud_dev', [], 'enqueue_at', [], 'edge_delay', []);

    % deadline 備份
    for i = 1:num_tasks
        task_set(i).deadline_orig = task_set(i).deadline;
    end

    % ===== 主迴圈 =====
    while current_time < simulation_time
        elapsed = current_time - last_time;
        time_budget = max(0, simulation_time - current_time);

        % 運算/通道釋放 + 待啟動轉入執行（僅資源時間線，指標不在此累計）
        [release, pending, available, ~] = release_update_with_pending( ...
            release, pending, available, elapsed);

        [chan_release, chan_available] = channel_release_update(chan_release, chan_available, elapsed);

        % 逾時倒數
        active_idx = find(~finished & [task_set.arrival_time] < current_time);
        for ii = 1:length(active_idx)
            idx = active_idx(ii);
            task_set(idx).deadline = task_set(idx).deadline - elapsed;
            if task_set(idx).deadline <= 0
                if ~finished(idx)
                    finished(idx) = true;
                    if label(idx) ~= STATE_DONE
                        label(idx) = STATE_DROP;
                        % layer_code 保持 0
                    end
                end
            end
        end

        % 可執行集合（排除：已完成/丟棄/正在等 e2c）
        waiting_ids = waiting_cloud.task_idx(:).';
        mask_runnable = ~finished & ([task_set.arrival_time] <= current_time) ...
                        & ~ismember(1:num_tasks, waiting_ids);
        runnable_idx = find(mask_runnable);

        if isempty(runnable_idx)
            last_time = current_time;
            next_rel  = find_next_event_time(release, pending, chan_release, current_time, task_set);
            current_time = min([next_rel, simulation_time]);
            continue;
        end

        % ===== Local：0-1 背包 =====
        selected = false(1, num_tasks);
        for d = 1:num_local
            cand = runnable_idx([task_set(runnable_idx).source] == d);
            if isempty(cand), continue; end

            eff = min([task_set(cand).deadline], time_budget);   % base_delay = 0
            mask = eff > eps;
            cand = cand(mask); eff = eff(mask);
            if isempty(cand), continue; end

            req = [task_set(cand).cycle] ./ eff;

            mask2 = req <= available.local(d);
            cand  = cand(mask2); eff = eff(mask2); req = req(mask2);
            if isempty(cand), continue; end

            values   = [task_set(cand).size];
            weights  = req;
            capacity = available.local(d);

            sel = knapsack01(values, weights, capacity);
            chosen = logical_index(sel, cand);

            for s = chosen
                if finished(s), continue; end
                remain_time = min(task_set(s).deadline, time_budget);
                req_freq    = task_set(s).cycle / remain_time;

                % 資源時間線：立刻開始計算
                available.local(d) = available.local(d) - req_freq;
                release.local{d}(end+1) = struct( ...
                    'id', s, 'duration', remain_time, 'required_freq', req_freq, ...
                    'energy_compute_rate', compute_power('local', power), ...
                    'transmit_delay_total', 0);

                total_score  = total_score + task_set(s).size;
                total_energy = total_energy + remain_time * compute_power('local', power); % 無傳輸
                success      = success + 1;
                label(s)     = STATE_DONE;
                finished(s)  = true;

                % 標記層級
                layer_code(s) = uint8(1);
                task_set(s).assigned_layer = "local";

                selected(s) = true;
            end
        end

        % ===== Edge：全域 knapsack（同時考慮 cap 與各來源 l2e 殘量）=====
        rem_idx = runnable_idx(~selected(runnable_idx));
        if ~isempty(rem_idx)
            thr       = [task_set(rem_idx).deadline];
            eff_execE = min(thr, time_budget) - [task_set(rem_idx).delay_edge];
            feas_time = eff_execE > 0;
            rem_idx   = rem_idx(feas_time);
        
            if ~isempty(rem_idx)
                % 需求頻率（在 edge 層的有效可執行時間）
                req_freqE = [task_set(rem_idx).cycle] ./ ...
                            (min([task_set(rem_idx).deadline], time_budget) - [task_set(rem_idx).delay_edge]);
        
                % 先處理edge 可用比例較高的裝置
                [~, sorted_edge_idx] = sort(available.edge ./ cpu_freq.edge, 'descend');
        
                for k = 1:length(sorted_edge_idx)
                    e = sorted_edge_idx(k);
                    if isempty(rem_idx), break; end
        
                    % 只留各 edge 裝置上可行的候選任務
                    feas_mask = (req_freqE <= cpu_freq.edge);
                    if ~any(feas_mask), continue; end
        
                    dev_idx  = rem_idx(feas_mask);
                    reqf_dev = req_freqE(feas_mask);
                    srcs_dev = [task_set(dev_idx).source];
        
                    % 以 l2e 傳輸視窗作為投影視窗，估算此 edge 在該視窗內可提供的 cap
                    horizon  = max([task_set(dev_idx).delay_edge]);
                    cap_proj = projected_capacity('edge', e, available, release, pending, horizon);
                    if cap_proj <= 0, continue; end
        
                    % 價值、l2e 殘量、求解
                    vals        = [task_set(dev_idx).size];
                    caps_local  = chan_available.local;     % ← l2e（每來源殘量）
                    sel         = knapsack01_with_l2e(vals, reqf_dev, cap_proj, srcs_dev, caps_local);
                    chosen      = logical_index(sel, dev_idx);
                    if isempty(chosen), continue; end
        
                    % 逐一原子化取得 l2e，成功者排入 edge（保持你原本的計分時機）
                    acquired = [];
                    for s = chosen
                        if finished(s), continue; end
                        src = task_set(s).source;
        
                        % 嘗試佔用 l2e（傳輸 delay_edge 秒，之後會自動釋放）
                        [ok, chan_available, chan_release] = ...
                            try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge, s);
                        if ~ok
                            continue;
                        end
        
                        % 在 edge 安排「待啟動」計算（start_after = delay_edge）
                        remain_time = min(task_set(s).deadline, time_budget) - task_set(s).delay_edge;
                        req_freq    = task_set(s).cycle / remain_time;
        
                        pending.edge{e}(end+1) = struct( ...
                            'id', s, 'start_after', task_set(s).delay_edge, ...
                            'duration', remain_time, 'required_freq', req_freq, ...
                            'energy_compute_rate', compute_power('edge', power), ...
                            'transmit_delay_total', task_set(s).delay_edge);
        
                        task_set(s).assigned_layer = "edge";
                        task_set(s).assigned_dev   = e;
        
                        total_score  = total_score + task_set(s).size;
                        total_energy = total_energy ...
                                     + task_set(s).delay_edge * power.transmit ... % l2e 傳輸能耗
                                     + remain_time * compute_power('edge', power); % edge 計算能耗
                        success      = success + 1;
                        label(s)     = STATE_DONE;
                        finished(s)  = true;

                        % 標記層級
                        layer_code(s) = uint8(2);
        
                        selected(s) = true;
                        acquired(end+1) = s;
                    end
        
                    % 從候選中移除已經成功佔到 l2e 的任務，並更新 req_freqE 以便下一個 edge 嘗試
                    if ~isempty(acquired)
                        rem_idx = rem_idx(~ismember(rem_idx, acquired));
                        if ~isempty(rem_idx)
                            thr        = [task_set(rem_idx).deadline];
                            eff_execE  = min(thr, time_budget) - [task_set(rem_idx).delay_edge];
                            req_freqE  = [task_set(rem_idx).cycle] ./ eff_execE;
                        else
                            req_freqE = [];
                        end
                    end
                end
            end
        end

        % ===== Cloud：CPU + l2e + e2c；A=兩通道都有→當下入帳；B=缺 e2c → waiting，只記 l2e 能耗 =====
        rem_idx = runnable_idx(~selected(runnable_idx));
        if ~isempty(rem_idx)
            thr       = [task_set(rem_idx).deadline];
            eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
            feas_time = eff_execC > 0;
            rem_idx   = rem_idx(feas_time);

            if ~isempty(rem_idx)
                [~, sorted_cloud_idx] = sort(available.cloud ./ cpu_freq.cloud, 'descend');
                for k = 1:length(sorted_cloud_idx)
                    c = sorted_cloud_idx(k); if isempty(rem_idx), break; end

                    thr       = [task_set(rem_idx).deadline];
                    eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
                    req_freqC = [task_set(rem_idx).cycle] ./ eff_execC;
                    vals_c    = [task_set(rem_idx).size];

                    feas_cpu_mask = (req_freqC <= cpu_freq.cloud);
                    idx_in_rem = find(feas_cpu_mask);
                    if isempty(idx_in_rem), continue; end

                    dev_idx  = rem_idx(idx_in_rem);
                    vals_dev = vals_c(idx_in_rem);
                    reqf_dev = req_freqC(idx_in_rem);
                    srcs_dev = [task_set(dev_idx).source];

                    % 還有 e2c ：用全域 knapsack01_with_e2c 同步考慮 cap + l2e + e2c
                    if isinf(chan_available.e2c) || (chan_available.e2c > 0)
                        caps_local = chan_available.local(:).';
                        if numel(caps_local) < max(srcs_dev), caps_local(max(srcs_dev)) = 0; end
                    
                        mask_cap    = caps_local(srcs_dev) > 0;
                        dev_idx_cap = dev_idx(mask_cap);
                    
                        chosen_both = [];
                        if ~isempty(dev_idx_cap)
                            horizon  = max([task_set(dev_idx_cap).delay_edge] + [task_set(dev_idx_cap).delay_cloud]);
                            cap_proj = projected_capacity('cloud', c, available, release, pending, horizon);
                            if cap_proj > 0
                                vals_cap = [task_set(dev_idx_cap).size];
                                reqf_cap = reqf_dev(mask_cap);
                                srcs_cap = srcs_dev(mask_cap);
                                K_avail  = chan_available.e2c;   % 可為 Inf
                                sel_both = knapsack01_with_e2c( ...
                                    vals_cap, reqf_cap, cap_proj, srcs_cap, caps_local, K_avail);
                                chosen_both = logical_index(sel_both, dev_idx_cap);
                            end
                        end
                    
                        acquired_both = [];
                        for s = chosen_both
                            if finished(s), continue; end
                            if ~isinf(chan_available.e2c) && (chan_available.e2c <= 0), break; end
                            src = task_set(s).source;
                    
                            % 先佔用 l2e
                            [ok, chan_available, chan_release] = ...
                                try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge, s);
                            if ~ok
                                continue;
                            end
                            % 再佔用 e2c
                            if ~isinf(chan_available.e2c)
                                if chan_available.e2c <= 0
                                    continue;
                                end
                                chan_available.e2c = chan_available.e2c - 1;
                            end
                            chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
                            if isfield(chan_release.e2c,'task_idx')
                                chan_release.e2c.task_idx(end+1) = s;
                            end
                    
                            % 排入 cloud 計算（待啟動；start_after = l2e + e2c）
                            remain_time = min(task_set(s).deadline, time_budget) ...
                                        - task_set(s).delay_edge - task_set(s).delay_cloud;
                            if remain_time <= 0
                                continue;
                            end
                            req_freq = task_set(s).cycle / remain_time;
                    
                            pending.cloud{c}(end+1) = struct( ...
                                'id', s, ...
                                'start_after', task_set(s).delay_edge + task_set(s).delay_cloud, ...
                                'duration', remain_time, ...
                                'required_freq', req_freq, ...
                                'energy_compute_rate', compute_power('cloud', power), ...
                                'transmit_delay_total', task_set(s).delay_edge + task_set(s).delay_cloud);
                    
                            task_set(s).assigned_layer = "cloud";
                            task_set(s).assigned_dev   = c;
                    
                            total_score  = total_score + task_set(s).size;
                            total_energy = total_energy ...
                                         + task_set(s).delay_edge  * power.transmit ... % l2e
                                         + task_set(s).delay_cloud * power.transmit ... % e2c
                                         + remain_time * compute_power('cloud', power);  % cloud 計算
                            success      = success + 1;
                            label(s)     = STATE_DONE;
                            finished(s)  = true;

                            % 標記層級
                            layer_code(s) = uint8(3);
                    
                            selected(s) = true;
                            acquired_both(end+1) = s; %#ok<AGROW>
                        end
                    
                        if ~isempty(acquired_both)
                            rem_idx = rem_idx(~ismember(rem_idx, acquired_both));
                            if ~isempty(rem_idx)
                                thr       = [task_set(rem_idx).deadline];
                                eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
                                req_freqC = [task_set(rem_idx).cycle] ./ eff_execC;
                            else
                                req_freqC = [];
                            end
                        end
                    end

                    % e2c = 0：先用 l2e 送到 edge 等 e2c（只記 l2e 能耗，不加分不算成功）
                    if ~isempty(rem_idx) && (~isinf(chan_available.e2c)) && (chan_available.e2c <= 0)
                        thr        = [task_set(rem_idx).deadline];
                        eff_execC  = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
                        req_freqC  = [task_set(rem_idx).cycle] ./ eff_execC;
                        feas_cpu   = (eff_execC > 0) & (req_freqC <= cpu_freq.cloud);
                        cand_idx   = find(feas_cpu);
                        if ~isempty(cand_idx)
                            dev_idx2   = rem_idx(cand_idx);
                            srcs_dev2  = [task_set(dev_idx2).source];
                            reqf_dev2  = req_freqC(cand_idx);

                            priority   = [task_set(dev_idx2).size];
                            [~, ord]   = sort(priority, 'descend');
                            dev_idx2   = dev_idx2(ord);
                            srcs_dev2  = srcs_dev2(ord);
                            reqf_dev2  = reqf_dev2(ord);

                            remain_cpu = cpu_freq.cloud; % 軟性預算
                            acquired_l2e_only = [];

                            for j = 1:numel(dev_idx2)
                                if remain_cpu <= 0, break; end
                                s   = dev_idx2(j);
                                if finished(s), continue; end
                                src = srcs_dev2(j);

                                if src<1 || src>numel(chan_available.local) || chan_available.local(src)<=0
                                    continue;
                                end
                                if reqf_dev2(j) > remain_cpu
                                    continue;
                                end

                                [ok, chan_available, chan_release] = ...
                                    try_acquire_l2e_channel(src, chan_available, chan_release, task_set(s).delay_edge, s);
                                if ~ok, continue; end

                                % 進 waiting_cloud
                                waiting_cloud = enqueue_waiting_cloud(waiting_cloud, s, c, current_time, task_set(s).delay_edge);
                                label(s) = STATE_WAIT;
                                % layer_code 保持 0（尚未執行）
                                selected(s) = true;

                                % === 只先記 l2e 送 edge 的傳輸能耗 ===
                                total_energy = total_energy + task_set(s).delay_edge * power.transmit;

                                acquired_l2e_only(end+1) = s; %#ok<AGROW>
                                remain_cpu = remain_cpu - reqf_dev2(j);
                            end

                            if ~isempty(acquired_l2e_only)
                                rem_idx = rem_idx(~ismember(rem_idx, acquired_l2e_only));
                                if ~isempty(rem_idx)
                                    thr       = [task_set(rem_idx).deadline];
                                    eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
                                    req_freqC = [task_set(rem_idx).cycle] ./ eff_execC;
                                else
                                    req_freqC = [];
                                end
                            end
                        end
                    end
                end
            end
        end

        % ===== 把 waiting_cloud 中「拿到 e2c」者，改為 cloud pending，加入執行 =====
        [waiting_cloud, scheduled_ids, eff_exec_list] = ...
            drain_waiting_cloud_pending_for_account(waiting_cloud, task_set, pending, available, ...
                                                    chan_available, chan_release, power, current_time, simulation_time);

        if ~isempty(scheduled_ids)
            for t = 1:numel(scheduled_ids)
                s = scheduled_ids(t);
                if finished(s), continue; end
                remain_time = eff_exec_list(t);
                total_score  = total_score + task_set(s).size;
                total_energy = total_energy ...
                             + task_set(s).delay_cloud * power.transmit ... % e2c
                             + remain_time * compute_power('cloud', power);   % cloud 計算
                success      = success + 1;
                label(s)     = STATE_DONE;
                finished(s)  = true;

                % 標記層級
                layer_code(s) = uint8(3);
                task_set(s).assigned_layer = "cloud";
            end
        end

        % ===== 推進時間 =====
        last_time = current_time;
        next_rel  = find_next_event_time(release, pending, chan_release, current_time, task_set);
        current_time = min([next_rel, simulation_time]);
    end

    % ===== 輸出=====
    result.success_rate = success / num_tasks;  
    result.energy       = total_energy;
    result.throughput   = total_score;          
    result.label        = label;
    result.assigned_layer = layer_code;   % 0/1/2/3

    % 各層完成數
    done_idx = (label == STATE_DONE);
    lc = layer_code(done_idx);
    result.completed_by_layer.local = nnz(lc == 1);
    result.completed_by_layer.edge  = nnz(lc == 2);
    result.completed_by_layer.cloud = nnz(lc == 3);

    % 各大小桶完成數（2/4/6/8/10 MB）
    % 以 (1,3], (3,5], (5,7], (7,9], (9,11] 當作 2/4/6/8/10 的區間
    result.size_bin_edges  = [1, 3, 5, 7, 9, 11];
    result.size_bin_labels = {'2 MB','4 MB','6 MB','8 MB','10 MB'};
    if any(done_idx)
        done_sizes = [task_set(done_idx).size].';
        result.completed_by_size_bins = histcounts(done_sizes, result.size_bin_edges);
    else
        result.completed_by_size_bins = zeros(1,5);
    end

    if VERBOSE
        fprintf('DONE=%d, DROP=%d, WAIT=%d, UNPROC=%d\n', ...
            nnz(label==3), nnz(label==1), nnz(label==2), nnz(label==0));
    end
end

% ---------- waiting_cloud → 當 e2c 可用就安排 cloud 的「待啟動」；並回傳 eff_exec 供入帳 ----------
function [waiting_cloud, scheduled_ids, eff_exec_list] = ...
    drain_waiting_cloud_pending_for_account(waiting_cloud, task_set, pending, available, ...
                                            chan_available, chan_release, power, now, simulation_time)

    scheduled_ids  = [];
    eff_exec_list  = [];
    if isempty(waiting_cloud.task_idx), return; end

    time_budget = max(0, simulation_time - now);
    keep_mask   = true(1, numel(waiting_cloud.task_idx));

    for q = 1:numel(waiting_cloud.task_idx)
        s = waiting_cloud.task_idx(q);
        c = waiting_cloud.cloud_dev(q);
        if s<1 || s>numel(task_set), continue; end

        % e2c 不可用 → 繼續等
        if ~(isinf(chan_available.e2c) || (chan_available.e2c > 0))
            continue;
        end

        % edge 已完成上傳，現在只需 cloud delay
        eff_exec = min(task_set(s).deadline, time_budget) - task_set(s).delay_cloud;
        if eff_exec <= 0
            continue;
        end

        % 取得 e2c（如果不是無限）
        if ~isinf(chan_available.e2c)
            chan_available.e2c = chan_available.e2c - 1;
        end
        chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
        if isfield(chan_release.e2c,'task_idx')
            chan_release.e2c.task_idx(end+1) = s;
        end

        % 安排 cloud 計算為「待啟動」（start_after = delay_cloud）
        req_freq = task_set(s).cycle / eff_exec;
        pending.cloud{c}(end+1) = struct( ...
            'id', s, 'start_after', task_set(s).delay_cloud, ...
            'duration', eff_exec, 'required_freq', req_freq, ...
            'energy_compute_rate', compute_power('cloud', power), ...
            'transmit_delay_total', waiting_cloud.edge_delay(q) + task_set(s).delay_cloud);

        keep_mask(q) = false;
        scheduled_ids(end+1) = s; %#ok<AGROW>
        eff_exec_list(end+1) = eff_exec; %#ok<AGROW>
    end

    waiting_cloud.task_idx   = waiting_cloud.task_idx(keep_mask);
    waiting_cloud.cloud_dev  = waiting_cloud.cloud_dev(keep_mask);
    waiting_cloud.enqueue_at = waiting_cloud.enqueue_at(keep_mask);
    waiting_cloud.edge_delay = waiting_cloud.edge_delay(keep_mask);
end

% ---------- 事件時間（包含：執行完成、待啟動開始、通道釋放、未來到達） ----------
function next_t = find_next_event_time(release, pending, chan_release, now, task_set)
    EPS = 1e-12; min_t = inf;

    % 執行完成（active release）
    layers = fieldnames(release);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = release.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            durs = [jobs.duration];
            durs = durs(durs > EPS);
            if ~isempty(durs)
                cand = now + min(durs);
                if cand < min_t, min_t = cand; end
            end
        end
    end

    % 待啟動（pending start）
    layers = fieldnames(pending);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = pending.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            sas = [jobs.start_after];
            sas = sas(sas > EPS);
            if ~isempty(sas)
                cand = now + min(sas);
                if cand < min_t, min_t = cand; end
            end
        end
    end

    % l2e 釋放
    if isfield(chan_release, 'local') && ~isempty(chan_release.local)
        for dev = 1:numel(chan_release.local)
            rec = chan_release.local{dev};
            if ~isstruct(rec) || ~isfield(rec, 'duration') || isempty(rec.duration), continue; end
            durs = rec.duration; durs = durs(durs > EPS);
            if ~isempty(durs)
                cand = now + min(durs);
                if cand < min_t, min_t = cand; end
            end
        end
    end

    % e2c 釋放
    if isfield(chan_release, 'e2c') && isstruct(chan_release.e2c) ...
            && isfield(chan_release.e2c, 'duration') && ~isempty(chan_release.e2c.duration)
        durs = chan_release.e2c.duration; durs = durs(durs > EPS);
        if ~isempty(durs)
            cand = now + min(durs);
            if cand < min_t, min_t = cand; end
        end
    end

    % 未來到達
    if ~isempty(task_set)
        arrs = [task_set.arrival_time]; arrs = arrs(arrs > now + EPS);
        if ~isempty(arrs)
            cand = min(arrs);
            if cand < min_t, min_t = cand; end
        end
    end

    next_t = min_t;
end

% ---------- 嘗試拿 l2e ----------
function [success, chan_available, chan_release] = try_acquire_l2e_channel(src, chan_available, chan_release, delay_edge, task_idx)
    if nargin < 5, task_idx = -1; end
    success = false;
    if src < 1 || src > numel(chan_available.local), return; end
    if chan_available.local(src) <= 0, return; end

    chan_available.local(src) = chan_available.local(src) - 1;

    rec = chan_release.local{src};
    if ~isstruct(rec) || ~isfield(rec,'duration') || ~isfield(rec,'task_idx')
        rec = struct('duration', [], 'task_idx', []);
    end
    rec.duration(end+1) = delay_edge;
    rec.task_idx(end+1) = task_idx;

    chan_release.local{src} = rec;
    success = true;
end

% ---------- 把等 e2c 任務放入佇列（記住已花的 edge delay） ----------
function waiting_cloud = enqueue_waiting_cloud(waiting_cloud, task_idx, assigned_cloud_dev, enqueue_time, edge_delay)
    waiting_cloud.task_idx(end+1)   = task_idx;
    waiting_cloud.cloud_dev(end+1)  = assigned_cloud_dev;
    waiting_cloud.enqueue_at(end+1) = enqueue_time;
    waiting_cloud.edge_delay(end+1) = edge_delay;
end

% ---------- 同步投影容量：在 horizon 後該層該裝置的可用 CPU ----------
function cap = projected_capacity(layer, dev, available, release, pending, horizon)
    cap = available.(layer)(dev);
    if horizon <= 0
        cap = max(0, cap);
        return;
    end

    % Active jobs：duration <= horizon → 在該時刻前釋放
    jobsA = release.(layer){dev};
    if ~isempty(jobsA)
        durs = [jobsA.duration];
        reqs = [jobsA.required_freq];
        cap = cap + sum(reqs(durs <= horizon));
    end

    % Pending jobs：start_after < horizon → horizon 時仍在跑的要扣
    jobsP = pending.(layer){dev};
    if ~isempty(jobsP)
        sas = [jobsP.start_after]; sas = sas(:).';
        req = [jobsP.required_freq]; req = req(:).';
        dur = [jobsP.duration]; dur = dur(:).';

        mask_start = sas < horizon;
        if any(mask_start)
            idx = find(mask_start);
            running_mask = (horizon - sas(idx)) < dur(idx);
            if any(running_mask)
                idx_running = idx(running_mask);
                cap = cap - sum(req(idx_running));
            end
        end
    end

    cap = max(0, cap);
end

% ---------- 釋放器（含 pending → active 的移轉；這裡不做指標入帳） ----------
function [release, pending, available, done_list] = release_update_with_pending(release, pending, available, elapsed)
    done_list = struct('id', {}, 'duration_used', {}, 'energy_compute_rate', {}, 'transmit_delay_total', {});
    layers = fieldnames(release);

    % pending：start_after 倒數；到 0 轉 active 並扣 CPU
    plyrs = fieldnames(pending);
    for i = 1:numel(plyrs)
        ly = plyrs{i}; cellArr = pending.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev};
            if isempty(jobs), continue; end
            for j = 1:numel(jobs)
                jobs(j).start_after = jobs(j).start_after - elapsed;
            end
            start_mask = [jobs.start_after] <= 0;
            if any(start_mask)
                to_start = jobs(start_mask);
                jobs     = jobs(~start_mask);

                for t = 1:numel(to_start)
                    reqf = to_start(t).required_freq;
                    available.(ly)(dev) = available.(ly)(dev) - reqf;
                    if available.(ly)(dev) < -1e-12
                        available.(ly)(dev) = 0;
                    end
                    release.(ly){dev}(end+1) = struct( ...
                        'id', to_start(t).id, ...
                        'duration', to_start(t).duration, ...
                        'required_freq', reqf, ...
                        'energy_compute_rate', to_start(t).energy_compute_rate, ...
                        'transmit_delay_total', to_start(t).transmit_delay_total);
                end
            end
            pending.(ly){dev} = jobs;
        end
    end

    % active：duration 倒數；<=0 釋放 CPU（不做指標入帳）
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = release.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            for j = 1:numel(jobs)
                jobs(j).duration = jobs(j).duration - elapsed;
            end
            done_mask = [jobs.duration] <= 0;
            if any(done_mask)
                released_freq = sum([jobs(done_mask).required_freq]);
                available.(ly)(dev) = available.(ly)(dev) + released_freq;
                jobs = jobs(~done_mask);
            end
            release.(ly){dev} = jobs;
        end
    end
end

% ---------- 通道釋放器 ----------
function [chan_release, chan_available] = channel_release_update(chan_release, chan_available, elapsed)
    for dev = 1:numel(chan_release.local)
        rec = chan_release.local{dev};
        if isempty(rec.duration), continue; end
        rec.duration = rec.duration - elapsed;
        release_mask = rec.duration <= 0;
        if any(release_mask)
            chan_available.local(dev) = chan_available.local(dev) + nnz(release_mask);
            rec.duration  = rec.duration(~release_mask);
            if isfield(rec,'task_idx') && ~isempty(rec.task_idx)
                rec.task_idx = rec.task_idx(~release_mask);
            end
        end
        chan_release.local{dev} = rec;
    end

    if isfield(chan_release,'e2c') && isfield(chan_release.e2c,'duration') && ~isempty(chan_release.e2c.duration)
        chan_release.e2c.duration = chan_release.e2c.duration - elapsed;
        release_mask = chan_release.e2c.duration <= 0;
        if any(release_mask)
            chan_available.e2c = chan_available.e2c + nnz(release_mask);
            chan_release.e2c.duration = chan_release.e2c.duration(~release_mask);
            if isfield(chan_release.e2c,'task_idx') && ~isempty(chan_release.e2c.task_idx)
                chan_release.e2c.task_idx = chan_release.e2c.task_idx(~release_mask);
            end
        end
    end
end

% ---------- knapsack 輔助：支援 logical 或 index 轉為實際任務索引 ----------
function chosen = logical_index(sel, base_idx)
    if islogical(sel)
        m = numel(base_idx);
        if numel(sel) > m, sel = sel(1:m); end
        if numel(sel) < m, sel(end+1:m) = false; end
        chosen = base_idx(sel);
    else
        pos = sel(:).';
        pos = pos(pos>=1 & pos<=numel(base_idx));
        chosen = base_idx(pos);
    end
end

% ---------- 取得該層的計算功耗 ----------
function p = compute_power(layer, power)
    switch layer
        case 'local'
            p = power.local;
        case 'edge'
            p = power.idle; 
        case 'cloud'
            p = power.idle;
        otherwise
            p = power.idle;
    end
end
