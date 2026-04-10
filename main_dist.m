%% ========== 固定任務數完成位置/完成大小數量圖 ==========
close all; clear; clc;

%% -------------------- 固定模擬參數 -------------------- %%
num_tasks_fixed  = 800;      % 固定任務數
num_simulations  = 100;      
simulation_time  = 120;      % 模擬總秒數
strategy_name    = 'prop';   % 呼叫 prop

%% -------------------- 圖片輸出設定 -------------------- %%
save_path = 'C:\Users\alantasi\Desktop\paper\論文方向\方向報告\進度報告\成果圖';
% prefix = 'random_local_1.2'; % 記得要改前綴
% prefix = 'self_local_1.5';
% prefix = 'each_size_v2';
prefix = 'test';
if ~exist(save_path, 'dir'), mkdir(save_path); end

% 調色盤（依序：藍、橘、綠、黃、紫）
palette = [0.20 0.60 1.00;
           1.00 0.55 0.30;
           0.30 0.85 0.39;
           0.95 0.77 0.06;
           0.55 0.35 0.95];

%% -------------------- 系統參數設定 -------------------- %%
power.local    = 0.9;
power.idle     = 0.3;
power.transmit = 1.3;

cpu_freq.local = 2e9;
cpu_freq.edge  = 5e9;
cpu_freq.cloud = 50e9;

num_local_devices = 200;
num_edge_servers  = 36;
num_cloud_servers = 1;

channel.local = 3;   % per-source L2E 併發上限
channel.edge  = 1;   % E2C 併發上限（每個 edge 彙整成 pool）

%% -------------------- 預先配置彙整容器 -------------------- %%
layer_counts_runs = zeros(num_simulations, 3);  % [local, edge, cloud]
size_bins_runs    = zeros(num_simulations, 5);  % [2,4,6,8,10] MB
success_rate_runs = zeros(num_simulations, 1);  % 成功率
throughput_runs   = zeros(num_simulations, 1);  % 吞吐量
energy_runs       = zeros(num_simulations, 1);

bin_edges  = [1, 3, 5, 7, 9, 11];
bin_labels = {'2 MB','4 MB','6 MB','8 MB','10 MB'};
STATE_DONE = 3;

%% -------------------- 多次執行並彙整（可改為 parfor） -------------------- %%
parfor r = 1:num_simulations
    % 產任務
    task_set = generate_tasks(num_tasks_fixed, num_local_devices, cpu_freq, simulation_time);

    % 執行策略 prop
    result = prop(task_set, power, cpu_freq, ...
                  num_local_devices, num_edge_servers, num_cloud_servers, ...
                  simulation_time, channel);

    % 基本檢查
    if ~isfield(result, 'assigned_layer') || ~isfield(result, 'label')
        error('prop 需回傳 result.assigned_layer 與 result.label');
    end

    % 完成索引
    done_idx = (result.label == STATE_DONE);

    % ---- 各層完成數 ----
    lc = result.assigned_layer(:);
    lc_done = lc(done_idx);
    layer_counts_runs(r, :) = [nnz(lc_done == 1), nnz(lc_done == 2), nnz(lc_done == 3)];

    % ---- 各大小桶完成數（2/4/6/8/10 MB）----
    done_sizes = [task_set(done_idx).size].';
    size_bins_runs(r, :) = histcounts(done_sizes, bin_edges);

    % ---- 指標 ----
    success_rate_runs(r) = result.success_rate;   % 新：成功率
    throughput_runs(r)   = result.throughput;     % 新：吞吐量（原 score）
    energy_runs(r)       = result.energy;
end

%% -------------------- 平均與標準差 -------------------- %%
layer_mean = mean(layer_counts_runs, 1);
layer_std  = std(layer_counts_runs, 0, 1);

size_mean  = mean(size_bins_runs, 1);
size_std   = std(size_bins_runs, 0, 1);

sr_mean    = mean(success_rate_runs);
thr_mean   = mean(throughput_runs);
eng_mean   = mean(energy_runs);

%% -------------------- 視覺化 -------------------- %%
% 各層完成任務數
fig1 = figure('Name', 'Completed by Layer (mean over runs)');
b1 = bar(layer_mean, 'LineWidth', 1.2, 'FaceColor','flat'); hold on; grid on;
set(gca, 'XTick', 1:3, 'XTickLabel', {'Local','Edge','Cloud'});
% 每根不同色
b1.CData = [palette(1,:); palette(5,:); palette(2,:)];
ylabel('Completed Tasks (count)');
title(sprintf('Completed by Layer (N=%d)', num_tasks_fixed));
hold off;

% 存圖
savefig(fig1, fullfile(save_path, sprintf('%s_layer.fig', prefix)));

% 各大小區間完成任務數
fig2 = figure('Name', 'Completed by Size bins (mean over runs)');
b2 = bar(size_mean, 'LineWidth', 1.2, 'FaceColor','flat'); hold on; grid on;
set(gca, 'XTick', 1:5, 'XTickLabel', bin_labels);
% 每根不同色
b2.CData = palette(1:5, :);
ylabel('Completed Tasks (count)');
title(sprintf('Completed by Size (N=%d)', num_tasks_fixed));
hold off;

% 存圖
savefig(fig2, fullfile(save_path, sprintf('%s_size.fig', prefix)));

%% -------------------- 簡要數值輸出 -------------------- %%
fprintf('=== Averages over %d runs (N=%d) ===\n', num_simulations, num_tasks_fixed);
fprintf('Success Rate: %.4f | Throughput(mean): %.2f | Energy(mean): %.2f\n', sr_mean, thr_mean, eng_mean);
fprintf('Layer mean counts: Local=%g, Edge=%g, Cloud=%g\n', layer_mean(1), layer_mean(2), layer_mean(3));
fprintf('Size bin means (2/4/6/8/10 MB): %s\n', mat2str(size_mean, 3));

function task_set = generate_tasks(num_tasks, num_local_devices, cpu_freq, simulation_time)
    SNR_dB = 20;
    SNR_linear = 10^(SNR_dB / 10);
    bandwidth_edge  = 20e6;  % bit/s
    bandwidth_cloud = 40e6;  % bit/s

    task_set = repmat(struct('id',0,'size',0,'cycle',0, ...
                             'deadline',0,'source',0, ...
                             'arrival_time',0,'vruntime',0, ...
                             'delay_edge',0,'delay_cloud',0), num_tasks, 1);

    % === sources 均勻裝置產生 ===
    src_pool = repmat(1:num_local_devices, 1, ceil(num_tasks/num_local_devices));
    src_pool = src_pool(randperm(length(src_pool)));
    sources  = src_pool(1:num_tasks).'; 

    % === arrival_times ===
    T = simulation_time - 100;  % 預留 100 秒讓任務完成
    grid_step = 0.1; % 每 0.1 秒都有機會產生任務
    arr_rand = rand(num_tasks,1) * T;
    arrival_times = round(arr_rand / grid_step) * grid_step;
    arrival_times = sort(arrival_times, 'ascend');

    % === [2,10] MB 連續均勻分布 ===
    size_min_MB = 2; size_max_MB = 10;
    sizes_MB = size_min_MB + (size_max_MB - size_min_MB) * rand(num_tasks,1);

    % 回填
    for i = 1:num_tasks
        task_set(i).id = i;
        selected_size_MB   = sizes_MB(i);
        task_set(i).size   = selected_size_MB;
        size_bit           = selected_size_MB * 8 * 1024 * 1024;   % bit
        task_set(i).cycle  = size_bit * 500;                       % cycles = bits × 500

        task_set(i).source       = sources(i);
        task_set(i).arrival_time = arrival_times(i);

        edge_delay  = size_bit / (bandwidth_edge  * log2(1 + SNR_linear));
        cloud_delay = size_bit /  bandwidth_cloud;
        task_set(i).delay_edge   = edge_delay;
        task_set(i).delay_cloud  = cloud_delay;

        % --- 隨機選取一個 local 執行時間 ×1.2 作為 deadline ---
        % Tloc_base       = ((2:10) * 8 * 1024 * 1024) * 500 / cpu_freq.local;
        % th_candidates   = 1.2 * Tloc_base;
        % task_set(i).deadline = th_candidates(randi(numel(th_candidates)));

        % --- 依任務大小類別設 deadline ---
        T_loc   = task_set(i).cycle / cpu_freq.local;
        T_edge  = task_set(i).delay_edge + task_set(i).cycle / cpu_freq.edge;
        T_cloud = task_set(i).delay_cloud + task_set(i).cycle / cpu_freq.cloud;
        cls = mod(i-1, 5) + 1;  % 類別 1..5
        % mult = [1.2, 1.05, 1.2, 1.05, 1.2];
        mult = [2, 1.5, 2, 1.5, 2.0];  % 各類別對應倍數
        base_vec = [T_loc, T_loc, T_edge, T_edge, T_cloud];
        task_set(i).deadline = mult(cls) * base_vec(cls);

        % --- 固定為 local 執行時間的 n 倍 ---
        % task_set(i).deadline = 1.5 * (task_set(i).cycle / cpu_freq.local);

        task_set(i).vruntime = 0;
    end
end
