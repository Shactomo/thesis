function result = greedy(task_set, power, cpu_freq, ...
                          num_local, num_edge, num_cloud, simulation_time, channel)

    % ===== 狀態標籤 =====
    % 0=未處理(含新任務/等資源)；1=丟棄；2=等 e2c；3=執行完畢（已排入）
    STATE_DROP = 1; STATE_WAIT = 2; STATE_DONE = 3;

    % ===== 初始化 =====
    current_time = 0; last_time = 0;
    total_energy = 0; total_score = 0; success = 0;
    num_tasks    = length(task_set);

    label    = zeros(1, num_tasks, 'double');
    finished = false(1, num_tasks);

    % 可用運算資源
    release.local = cell(1, num_local);   available.local = zeros(1, num_local);
    for i = 1:num_local
        release.local{i}   = struct('id', {}, 'duration', {}, 'required_freq', {}, 'pwr', {});
        available.local(i) = cpu_freq.local;
    end
    release.edge = cell(1, num_edge);     available.edge  = zeros(1, num_edge);
    for i = 1:num_edge
        release.edge{i}    = struct('id', {}, 'duration', {}, 'required_freq', {}, 'pwr', {});
        available.edge(i)  = cpu_freq.edge;
    end
    release.cloud = cell(1, num_cloud);   available.cloud = zeros(1, num_cloud);
    for i = 1:num_cloud
        release.cloud{i}   = struct('id', {}, 'duration', {}, 'required_freq', {}, 'pwr', {});
        available.cloud(i) = cpu_freq.cloud;
    end

    % 待開始（傳輸中或等待開始）的佇列；reserved_req=已保留 CPU 頻寬
    pending.local = cell(1, num_local);
    for i = 1:num_local, pending.local{i} = struct('id', {}, 'start_after', {}, 'reserved_req', {}); end
    pending.edge  = cell(1, num_edge);
    for i = 1:num_edge,  pending.edge{i}  = struct('id', {}, 'start_after', {}, 'reserved_req', {}); end
    pending.cloud = cell(1, num_cloud);
    for i = 1:num_cloud, pending.cloud{i} = struct('id', {}, 'start_after', {}, 'reserved_req', {}); end

    % 通道資源
    chan_available.local = repmat(channel.local, 1, num_local);  % l2e per-source
    chan_available.e2c   = channel.edge * num_edge;               % e2c pool

    chan_release.local = cell(1, num_local);
    for i = 1:num_local, chan_release.local{i} = struct('duration', [], 'task_idx', []); end
    chan_release.e2c = struct('duration', [], 'task_idx', []);

    % 等 e2c 佇列
    waiting_cloud = struct('task_idx', [], 'cloud_dev', [], 'enqueue_at', []);

    % 門檻（改名為 deadline）備份
    for i = 1:num_tasks, task_set(i).deadline_orig = task_set(i).deadline; end

    % ===== 主迴圈 =====
    while current_time < simulation_time
        elapsed = current_time - last_time;

        % 運算釋放
        [release, available, ~, energy_compute] = release_update(release, available, elapsed);
        % energy_compute 由於 pwr=0 將為 0；保留接口不動
        total_energy = total_energy + energy_compute;

        % 通道釋放
        [chan_release, chan_available] = channel_release_update(chan_release, chan_available, elapsed);

        % 先讓 pending 的 start_after 以真實 elapsed倒數
        time_budget = max(0, simulation_time - current_time);
        [pending, release] = pending_update(pending, release, ...
                                            elapsed, current_time, simulation_time, ...
                                            task_set, power, time_budget);

        % 先把 waiting_cloud 盡量轉成 cloud pending（優先使用剛釋放的 e2c）
        [waiting_cloud, energy_e2c, pending, scheduled_ids, chan_available, chan_release, available, eff_exec_list] = ...
            drain_waiting_cloud_to_pending( ...
                waiting_cloud, task_set, pending, chan_available, chan_release, available, power, current_time, simulation_time);
        % e2c 傳輸能耗
        total_energy = total_energy + energy_e2c;
        % drain 成功時一次性入帳cloud 計算能耗
        if ~isempty(scheduled_ids)
            for t = 1:numel(scheduled_ids)
                total_energy = total_energy + eff_exec_list(t) * compute_power('cloud', power);
            end
        end

        % drain 成功轉 pending.cloud 才記成功
        for k = 1:numel(scheduled_ids)
            s = scheduled_ids(k);
            if ~finished(s)
                finished(s) = true; label(s) = STATE_DONE; success = success + 1; total_score = total_score + task_set(s).size;
            end
        end

        % 逾時倒數
        active_idx = find(~finished & ([task_set.arrival_time] < current_time));
        for i = 1:length(active_idx)
            idx = active_idx(i);
            task_set(idx).deadline = task_set(idx).deadline - elapsed;
            if task_set(idx).deadline <= 0
                finished(idx) = true;
                if label(idx) ~= STATE_DONE, label(idx) = STATE_DROP; end
            end
        end

        % 可執行集合（排除已完成/丟棄/waiting cloud 中）
        waiting_ids = waiting_cloud.task_idx(:).';
        mask_runnable = ~finished & ([task_set.arrival_time] <= current_time) & ~ismember(1:num_tasks, waiting_ids);
        runnable_idx = find(mask_runnable);

        if isempty(runnable_idx)
            % pending 倒數並嘗試啟動（elapsed=0：只觸發 start，不改能耗）
            [pending, release] = pending_update(pending, release, ...
                                                0, current_time, simulation_time, ...
                                                task_set, power, time_budget);
            last_time = current_time;
            next_rel  = find_next_event_time(release, chan_release, pending, current_time, task_set);
            current_time = min([next_rel, simulation_time]);
            continue;
        end

        selected = false(1, num_tasks);

        % ========== Local：Largest-First；平手→索引小者優先 ==========
        for d = 1:num_local
            loc_idx = runnable_idx([task_set(runnable_idx).source] == d);
            if isempty(loc_idx), continue; end
            thr      = [task_set(loc_idx).deadline];
            eff_exec = min(thr, time_budget);
            feas     = eff_exec > 0; loc_idx = loc_idx(feas);
            if isempty(loc_idx), continue; end

            sizes = [task_set(loc_idx).size]';
            inds  = loc_idx(:);
            [~, ord] = sortrows([sizes, inds], [-1 1]);   % size desc, index asc
            loc_idx  = loc_idx(ord);

            rem_cap = available.local(d);
            for s = loc_idx
                if selected(s), continue; end
                eff_s = min(task_set(s).deadline, time_budget);
                if eff_s <= 0, continue; end
                req_s = task_set(s).cycle / eff_s;
                if req_s <= rem_cap
                    % 立刻保留、掛 pending
                    available.local(d) = available.local(d) - req_s;
                    pending.local{d}(end+1) = struct('id', s, 'start_after', 0, 'reserved_req', req_s);
                    selected(s) = true;

                    if ~finished(s)
                        total_energy = total_energy + eff_s * compute_power('local', power);
                        finished(s)  = true; label(s) = STATE_DONE; success = success + 1; total_score = total_score + task_set(s).size;
                    end
                    rem_cap = rem_cap - req_s;
                end
            end
        end

        % ========== Edge：Largest-First；平手→索引小 ==========
        rem_idx = runnable_idx(~selected(runnable_idx));
        if ~isempty(rem_idx)
            thr = [task_set(rem_idx).deadline];
            eff_execE = min(thr, time_budget) - [task_set(rem_idx).delay_edge];
            feas_time = eff_execE > 0; rem_idx = rem_idx(feas_time);
            if ~isempty(rem_idx)
                sizes = [task_set(rem_idx).size]'; inds  = rem_idx(:);
                [~, ord] = sortrows([sizes, inds], [-1 1]);
                cand_all = rem_idx(ord);

                for e = 1:num_edge
                    rem_cap_e = available.edge(e);
                    for z = 1:numel(cand_all)
                        s = cand_all(z); if selected(s), continue; end
                        src = task_set(s).source;
                        if ~(src>=1 && src<=numel(chan_available.local) && chan_available.local(src)>0), continue; end
                        eff_s = min(task_set(s).deadline, time_budget) - task_set(s).delay_edge; if eff_s<=0, continue; end
                        req_s = task_set(s).cycle / eff_s;
                        if req_s <= rem_cap_e
                            % 先拿 l2e（成功才繼續）
                            [ok, chan_available, chan_release] = try_acquire_l2e_channel(s, src, chan_available, chan_release, task_set(s).delay_edge);
                            if ~ok, continue; end
                            total_energy = total_energy + task_set(s).delay_edge * power.transmit;

                            % 保留 edge CPU、掛 pending
                            available.edge(e) = available.edge(e) - req_s;
                            pending.edge{e}(end+1) = struct('id', s, 'start_after', task_set(s).delay_edge, 'reserved_req', req_s);
                            selected(s) = true;

                            if ~finished(s)
                                total_energy = total_energy + eff_s * compute_power('edge', power);
                                finished(s)  = true; label(s) = STATE_DONE; success = success + 1; total_score = total_score + task_set(s).size;
                            end
                            rem_cap_e = rem_cap_e - req_s;
                        end
                    end
                end
            end
        end

        % ========== Cloud：Largest-First；平手→索引小 ==========
        rem_idx = runnable_idx(~selected(runnable_idx));
        if ~isempty(rem_idx)
            thr = [task_set(rem_idx).deadline];
            eff_execC = min(thr, time_budget) - [task_set(rem_idx).delay_edge] - [task_set(rem_idx).delay_cloud];
            feas_time = eff_execC > 0; rem_idx = rem_idx(feas_time);
            if ~isempty(rem_idx)
                sizes = [task_set(rem_idx).size]'; inds  = rem_idx(:);
                [~, ord] = sortrows([sizes, inds], [-1 1]);
                cand_all = rem_idx(ord);

                for c = 1:num_cloud
                    rem_cap_c = available.cloud(c);
                    for z = 1:numel(cand_all)
                        s = cand_all(z); if selected(s), continue; end
                        src = task_set(s).source;
                        if ~(src>=1 && src<=numel(chan_available.local) && chan_available.local(src)>0), continue; end
                        eff_s = min(task_set(s).deadline, time_budget) - task_set(s).delay_edge - task_set(s).delay_cloud; if eff_s<=0, continue; end
                        req_s = task_set(s).cycle / eff_s;

                        % e2c 有量 且 雲端 CPU 可保留 → 直接保留並掛 pending.cloud
                        if (chan_available.e2c > 0) && (req_s <= rem_cap_c)
                            % l2e
                            [ok, chan_available, chan_release] = try_acquire_l2e_channel(s, src, chan_available, chan_release, task_set(s).delay_edge);
                            if ~ok, continue; end
                            total_energy = total_energy + task_set(s).delay_edge * power.transmit;
                            % e2c
                            chan_available.e2c = chan_available.e2c - 1;
                            chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
                            chan_release.e2c.task_idx(end+1)  = s;
                            total_energy = total_energy + task_set(s).delay_cloud * power.transmit;

                            % 保留雲端 CPU
                            available.cloud(c) = available.cloud(c) - req_s;
                            pending.cloud{c}(end+1) = struct('id', s, 'start_after', task_set(s).delay_edge + task_set(s).delay_cloud, 'reserved_req', req_s);
                            selected(s) = true;

                            if ~finished(s)
                                total_energy = total_energy + eff_s * compute_power('cloud', power);
                                finished(s)  = true; label(s) = STATE_DONE; success = success + 1; total_score = total_score + task_set(s).size;
                            end
                            rem_cap_c = rem_cap_c - req_s;

                        % B) e2c=0 → 先 l2e 到 edge 等 e2c（不保留雲端 CPU，不記成功）
                        elseif (chan_available.e2c <= 0) && (req_s <= rem_cap_c)
                            [ok, chan_available, chan_release] = try_acquire_l2e_channel(s, src, chan_available, chan_release, task_set(s).delay_edge);
                            if ~ok, continue; end
                            % 只先記 l2e 的傳輸能耗
                            total_energy = total_energy + task_set(s).delay_edge * power.transmit;

                            waiting_cloud = enqueue_waiting_cloud(waiting_cloud, s, c, current_time);
                            label(s) = STATE_WAIT; selected(s) = true;
                        end
                    end
                end
            end
        end

        % 嘗試讓剛掛入的 pending 立即開始（elapsed=0）
        [pending, release] = pending_update(pending, release, ...
                                            0, current_time, simulation_time, ...
                                            task_set, power, time_budget);

        % 推進時間
        last_time = current_time;
        next_rel  = find_next_event_time(release, chan_release, pending, current_time, task_set);
        current_time = min([next_rel, simulation_time]);
    end

    % ===== 輸出（欄位改名）=====
    result.success_rate = success / num_tasks;  
    result.energy       = total_energy;
    result.throughput   = total_score;          
    result.label        = label;
end

% ---------- waiting_cloud → cloud pending（當 e2c 可用且雲端 CPU 可保留） ----------
function [waiting_cloud, energy_e2c, pending, scheduled_ids, chan_available, chan_release, available, eff_exec_list] = ...
    drain_waiting_cloud_to_pending(waiting_cloud, task_set, pending, chan_available, chan_release, available, power, now, simulation_time)

    energy_e2c = 0; scheduled_ids = []; eff_exec_list = [];
    if isempty(waiting_cloud.task_idx), return; end

    keep_mask   = true(1, numel(waiting_cloud.task_idx));
    time_budget = max(0, simulation_time - now);

    for q = 1:numel(waiting_cloud.task_idx)
        s = waiting_cloud.task_idx(q); c = waiting_cloud.cloud_dev(q);
        if s<1 || s>numel(task_set), continue; end

        if ~(chan_available.e2c > 0), continue; end

        eff_exec = min(task_set(s).deadline, time_budget) - task_set(s).delay_cloud;
        if eff_exec <= 0, continue; end
        req_freq = task_set(s).cycle / eff_exec;
        if available.cloud(c) < req_freq, continue; end  % 雲端 CPU 必須可保留

        % 取得 e2c
        chan_available.e2c = chan_available.e2c - 1;
        chan_release.e2c.duration(end+1) = task_set(s).delay_cloud;
        chan_release.e2c.task_idx(end+1)  = s;
        energy_e2c = energy_e2c + task_set(s).delay_cloud * power.transmit;

        % 保留雲端 CPU，掛 cloud pending
        pending.cloud{c}(end+1) = struct('id', s, 'start_after', task_set(s).delay_cloud, 'reserved_req', req_freq);
        available.cloud(c) = available.cloud(c) - req_freq;

        keep_mask(q) = false; 
        scheduled_ids(end+1) = s; %#ok<AGROW>
        eff_exec_list(end+1) = eff_exec; %#ok<AGROW>
    end

    waiting_cloud.task_idx   = waiting_cloud.task_idx(keep_mask);
    waiting_cloud.cloud_dev  = waiting_cloud.cloud_dev(keep_mask);
    waiting_cloud.enqueue_at = waiting_cloud.enqueue_at(keep_mask);
end

% ---------- 將 pending（start_after 倒數至 0）轉入真正執行 ----------
function [pending, release] = pending_update(pending, release, ...
    elapsed, now, simulation_time, task_set, power, time_budget)

    layers = fieldnames(pending);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = pending.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            for j = 1:numel(jobs), jobs(j).start_after = jobs(j).start_after - elapsed; end

            ready_mask = [jobs.start_after] <= 0;
            if any(ready_mask)
                idxs = find(ready_mask);
                for j = idxs
                    s = jobs(j).id; if s==-1, continue; end
                    req_reserved = jobs(j).reserved_req;
                    dur = task_set(s).cycle / req_reserved;  % 用保留頻寬反推執行時間

                    if isempty(release.(ly){dev}) || ~isstruct(release.(ly){dev})
                        release.(ly){dev} = struct('id', {}, 'duration', {}, 'required_freq', {}, 'pwr', {});
                    end
                    % 執行能耗不在這裡算（避免重複）
                    pwr = 0;

                    release.(ly){dev}(end+1) = struct('id', s, 'duration', dur, ...
                                                      'required_freq', req_reserved, 'pwr', pwr);
                    jobs(j).id = -1;
                end
                jobs = jobs([jobs.id] ~= -1);
            end

            pending.(ly){dev} = jobs;
        end
    end
end

% ---------- CPU 釋放器 ----------
function [release, available, completed_ids, energy_step] = release_update(release, available, elapsed)
    completed_ids = []; energy_step = 0;
    layers = fieldnames(release);
    for i = 1:numel(layers)
        ly = layers{i}; cellArr = release.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            % 累積能耗：pwr 全設為 0（能耗已在排入當下入帳）
            for j = 1:numel(jobs)
                run_dt = min(elapsed, max(0, jobs(j).duration));
                energy_step = energy_step + run_dt * jobs(j).pwr;
            end
            for j = 1:numel(jobs)
                jobs(j).duration = jobs(j).duration - elapsed;
            end
            done_mask = [jobs.duration] <= 0;
            if any(done_mask)
                released_freq = sum([jobs(done_mask).required_freq]);
                available.(ly)(dev) = available.(ly)(dev) + released_freq;
                completed_ids = [completed_ids, [jobs(done_mask).id]]; %#ok<AGROW>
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
        if isempty(rec) || ~isstruct(rec) || ~isfield(rec,'duration'), continue; end
        if isempty(rec.duration), continue; end
        rec.duration = rec.duration - elapsed;
        release_mask = rec.duration <= 0;
        if any(release_mask)
            chan_available.local(dev) = chan_available.local(dev) + nnz(release_mask);
            rec.duration = rec.duration(~release_mask);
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

% ---------- 找下一個事件時間 ----------
function next_t = find_next_event_time(release, chan_release, pending, now, task_set)
    EPS = 1e-12; min_t = inf;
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
    if isfield(chan_release, 'local') && ~isempty(chan_release.local)
        for dev = 1:numel(chan_release.local)
            rec = chan_release.local{dev};
            if ~isstruct(rec) || ~isfield(rec,'duration') || isempty(rec.duration), continue; end
            durs = rec.duration; durs = durs(durs > EPS);
            if isempty(durs), continue; end
            cand = now + min(durs); if cand < min_t, min_t = cand; end
        end
    end
    if isfield(chan_release, 'e2c') && isstruct(chan_release.e2c) && isfield(chan_release.e2c,'duration') && ~isempty(chan_release.e2c.duration)
        durs = chan_release.e2c.duration; durs = durs(durs > EPS);
        if ~isempty(durs)
            cand = now + min(durs); if cand < min_t, min_t = cand; end
        end
    end
    pl = fieldnames(pending);
    for i = 1:numel(pl)
        ly = pl{i}; cellArr = pending.(ly);
        if ~iscell(cellArr), continue; end
        for dev = 1:numel(cellArr)
            jobs = cellArr{dev}; if isempty(jobs), continue; end
            sa = [jobs.start_after]; sa = sa(sa > EPS); if isempty(sa), continue; end
            cand = now + min(sa); if cand < min_t, min_t = cand; end
        end
    end
    if ~isempty(task_set)
        arrs = [task_set.arrival_time]; arrs = arrs(arrs > now + EPS);
        if ~isempty(arrs), cand = min(arrs); if cand < min_t, min_t = cand; end, end
    end
    next_t = min_t;
end

% ---------- 嘗試拿 l2e；正確記錄 task_idx ----------
function [success, chan_available, chan_release] = try_acquire_l2e_channel(task_idx, src, chan_available, chan_release, delay_edge)
    success = false;
    if src < 1 || src > numel(chan_available.local), return; end
    if chan_available.local(src) <= 0, return; end
    chan_available.local(src) = chan_available.local(src) - 1;
    rec = chan_release.local{src};
    if ~isstruct(rec) || ~isfield(rec,'duration') || ~isfield(rec,'task_idx')
        rec = struct('duration', [], 'task_idx', []);
    end
    rec.duration(end+1) = delay_edge;
    rec.task_idx(end+1) = task_idx;  % 正確記錄任務索引
    chan_release.local{src} = rec; success = true;
end

% ---------- 把等 e2c 任務放入佇列 ----------
function waiting_cloud = enqueue_waiting_cloud(waiting_cloud, task_idx, assigned_cloud_dev, enqueue_time)
    waiting_cloud.task_idx(end+1)   = task_idx;
    waiting_cloud.cloud_dev(end+1)  = assigned_cloud_dev;
    waiting_cloud.enqueue_at(end+1) = enqueue_time;
end

% ---------- 取得該層的計算功耗 ----------
function p = compute_power(layer, power)
    switch layer
        case 'local'
            p = power.local;
        case 'edge'
            p = power.idle;   % 若你把 prop2 改為 power.edge，這裡同步改
        case 'cloud'
            p = power.idle;   % 若你把 prop2 改為 power.cloud，這裡同步改
        otherwise
            p = power.idle;
    end
end
