%% ======= 各任務大小 throughput/success rate/energy 比較圖 =======
close all; clear; clc;

%% -------------------- 模擬參數設定 -------------------- %%
task_counts = 100:100:1000;     % 任務數變化範圍 100:100:1000;
num_simulations = 100;           % 每組任務數下重複次數
simulation_time = 120;           % 每次模擬秒數
strategies = {'random', 'greedy', 'prop'};      

%% -------------------- 系統參數設定 -------------------- %%
power.local = 0.9;     % 本地執行功耗 (W)
power.idle  = 0.3;     % 本地閒置功耗 (W)
power.transmit = 1.3;  % 傳輸能耗

cpu_freq.local = 2e9;    % 本地端 CPU 頻率 (Hz)，每秒幾次cycle
cpu_freq.edge  = 5e9;    % 邊緣端 CPU 頻率 (Hz)
cpu_freq.cloud = 50e9;   % 雲端端 CPU 頻率 (Hz)

num_local_devices = 200;
num_edge_servers  = 36;
num_cloud_servers = 1;

channel.local = 3; % l2e/device
channel.edge = 1;  % e2c/ES

tic;
%% -------------------- 儲存模擬結果 -------------------- %%
results = struct();
for s = 1:length(strategies)
    strategy = strategies{s};
    results.(strategy).success_rate = zeros(length(task_counts), 1);
    results.(strategy).throughput   = zeros(length(task_counts), 1);
    results.(strategy).energy       = zeros(length(task_counts), 1);
end

%% -------------------- 模擬主迴圈 -------------------- %%
for t = 1:length(task_counts)
    num_tasks = task_counts(t);
    fprintf("任務數: %d\n", num_tasks);

    % 為該任務數預先產生所有模擬所需的任務集
    task_sets = cell(num_simulations, 1);
    for sim = 1:num_simulations
        task_sets{sim} = generate_tasks(num_tasks, num_local_devices, cpu_freq, simulation_time);
    end
    
    for s = 1:length(strategies)
        strategy = strategies{s};
        fprintf("%s\n", strategy);
        success_rate_tmp = zeros(num_simulations, 1);  % 原 throughput
        throughput_tmp   = zeros(num_simulations, 1);  % 原 score
        energy_tmp       = zeros(num_simulations, 1);

        parfor sim = 1:num_simulations
            task_set = task_sets{sim};
            
            % for i = 1:length(task_set)
            %     fprintf('ID = %d, arrival_time = %.1f, deadline = %f, size = %d\n', ...
            %         task_set(i).id, task_set(i).arrival_time, task_set(i).deadline, task_set(i).size);
            % end

            % profile on
            result = run_strategy(strategy, task_set, power, cpu_freq, ...
                      num_local_devices, num_edge_servers, num_cloud_servers, simulation_time, channel);
            % profile off
            % profile viewer
            
            success_rate_tmp(sim) = result.success_rate; 
            throughput_tmp(sim)   = result.throughput;    
            energy_tmp(sim)       = result.energy;
        end

        results.(strategy).success_rate(t) = mean(success_rate_tmp);
        results.(strategy).throughput(t)   = mean(throughput_tmp);
        results.(strategy).energy(t)       = mean(energy_tmp);
        % fprintf("strategy: %s, success_rate: %f\n", strategy, results.(strategy).success_rate(t))
    end
end
elapsed_time = toc;
fprintf('新執行時間：%.4f 秒\n', elapsed_time);

%% -------------------- 繪製結果圖表 -------------------- %%
metrics = {'success_rate', 'throughput', 'energy'};
ylabels   = {'Success Rate', 'Throughput', 'Energy (J)'};

% 顯示名稱映射
displayNames = containers.Map();
displayNames('success_rate') = 'Success Rate';
displayNames('throughput')   = 'Throughput';
displayNames('energy')       = 'Energy';

% 圖片設定
save_path = 'C:\Users\alantasi\Desktop\paper\論文方向\方向報告\進度報告\成果圖';
prefix = 'random_local_1.2'; % 記得要改前綴
% prefix = 'self_local_1.5';
% prefix = 'each_size_v2';
% prefix = 'test';

% 定義 marker 樣式
markerStyles = containers.Map();
markerStyles('random')  = 'o';  % 圓形
markerStyles('prop')    = 's';  % 方形
markerStyles('greedy') = 'd';  % 菱形
markerStyles('test')    = 's';  % 方形

% 圖例標籤
legendLabels = containers.Map();
legendLabels('prop')   = 'TOJTS';
legendLabels('greedy') = 'Greedy';
legendLabels('random') = 'Random';

for i = 1:length(metrics)
    metric = metrics{i};
    figure;
    hold on;

    for s = 1:length(strategies)
        strategy = strategies{s};
        marker = markerStyles(strategy);

        % 使用對照表決定圖例名稱
        if isKey(legendLabels, strategy)
            legendName = legendLabels(strategy);
        else
            legendName = strategy;
        end

        plot(task_counts, results.(strategy).(metric), ...
        ['-' marker], 'DisplayName', legendName, 'LineWidth', 1.5);
    end
    title([displayNames(metric) ' vs. Number of Tasks']);
    xlabel('Number of Tasks');
    ylabel(ylabels{i});
    legend('Location', 'best');
    grid on;

    % 自動存圖
    file_name = sprintf('%s_%s.fig', prefix, metric);
    full_path = fullfile(save_path, file_name);
    saveas(gcf, full_path);
end

function task_set = generate_tasks(num_tasks, num_local_devices, cpu_freq, simulation_time)
    SNR_dB = 20;
    SNR_linear = 10^(SNR_dB / 10);
    bandwidth_edge  = 20e6;  % bit/s, 20 MHz
    bandwidth_cloud = 40e6;  % bit/s, 40 MHz
    
    % === 初始化結構 ===
    task_set = repmat(struct('id',0,'size',0,'cycle',0, ...
                             'deadline',0,'source',0, ...
                             'arrival_time',0,'vruntime',0, ...
                             'delay_edge',0,'delay_cloud',0), num_tasks, 1);

    % === sources 均勻裝置產生 ===
    src_pool = repmat(1:num_local_devices, 1, ceil(num_tasks/num_local_devices));
    src_pool = src_pool(randperm(length(src_pool)));
    sources  = src_pool(1:num_tasks).';  

    % === arrival_times ===
    T = simulation_time - 100;     % 預留 100 秒讓任務完成
    grid_step = 0.1; % 每 0.1 秒都有機會產生任務
    arr_rand = rand(num_tasks,1) * T;
    arrival_times = round(arr_rand / grid_step) * grid_step;
    arrival_times = sort(arrival_times, 'ascend');  

    % === [2,10] MB 連續均勻分布 ===
    size_min_MB = 2; size_max_MB = 10;
    sizes_MB = size_min_MB + (size_max_MB - size_min_MB) * rand(num_tasks,1);

    for i = 1:num_tasks
        task_set(i).id = i;

        % 大小（MB）→ bits → cycles
        selected_size_MB   = sizes_MB(i);
        task_set(i).size   = selected_size_MB;
        size_bit           = selected_size_MB * 8 * 1024 * 1024;   % bit
        task_set(i).cycle  = size_bit * 500;                       % cycles = bits × 500

        % 來源與到達時間
        task_set(i).source       = sources(i);
        task_set(i).arrival_time = arrival_times(i);

        % 傳輸延遲
        edge_delay  = size_bit / (bandwidth_edge  * log2(1 + SNR_linear));
        cloud_delay = size_bit /  bandwidth_cloud;
        task_set(i).delay_edge   = edge_delay;
        task_set(i).delay_cloud  = cloud_delay;

        % ===== Deadline 設定 =====

        % --- 隨機選取一個 local 執行時間 ×1.2 作為 deadline ---
        Tloc_base       = ((2:10) * 8 * 1024 * 1024) * 500 / cpu_freq.local;
        th_candidates   = 1.2 * Tloc_base;
        task_set(i).deadline = th_candidates(randi(numel(th_candidates)));

        % --- 依任務大小類別設 deadline ---
        % T_loc   = task_set(i).cycle / cpu_freq.local;
        % T_edge  = task_set(i).delay_edge + task_set(i).cycle / cpu_freq.edge;
        % T_cloud = task_set(i).delay_cloud + task_set(i).cycle / cpu_freq.cloud;
        % cls = mod(i-1, 5) + 1;  % 類別 1..5
        % % mult = [1.2, 1.05, 1.2, 1.05, 1.2];
        % mult = [2, 1.5, 2, 1.5, 2.0];  % 各類別對應倍數
        % base_vec = [T_loc, T_loc, T_edge, T_edge, T_cloud];
        % task_set(i).deadline = mult(cls) * base_vec(cls);

        % --- 固定為 local 執行時間的 n 倍 ---
        % task_set(i).deadline = 1.5 * (task_set(i).cycle / cpu_freq.local);

        % --- 固定為 edge 可完成的時間 ---
        % task_set(i).deadline = 1.0 * (task_set(i).delay_edge + task_set(i).cycle / cpu_freq.edge);

        % --- 固定為 cloud 可完成的時間 ---
        % task_set(i).deadline = 4.0 * (task_set(i).delay_cloud + task_set(i).cycle / cpu_freq.cloud);

        task_set(i).vruntime = 0;
    end
end

function result = run_strategy(name, task_set, power, cpu_freq, ...
                               num_local, num_edge, num_cloud, simulation_time, channel)
    switch name
        case 'random'
            result = random(task_set, power, cpu_freq, ...
                            num_local, num_edge, num_cloud, simulation_time, channel);
        case 'greedy' 
            result = greedy(task_set, power, cpu_freq, ...
                             num_local, num_edge, num_cloud, simulation_time, channel);
        case 'prop' 
            result = prop(task_set, power, cpu_freq, ... 
                             num_local, num_edge, num_cloud, simulation_time, channel);
        otherwise
            error(['Unknown strategy: ' name]);
    end
end
