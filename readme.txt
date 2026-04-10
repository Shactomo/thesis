建置環境: MATLAB R2024a
以下依順序簡介 main.m、main_dist.m、random.m、greedy.m、prop.m、release_update.m、knapsack01.m、knapsack01_with_l2e.m、knapsack01_with_e2c.m
於各程式內皆有更詳細的註解
-----------------------------------------------------------------------------------
main.m：各任務數量下，三種策略的 throughput / success rate / energy 比較結果

主要功能:
  - 針對不同任務數 (task_counts)，重複模擬多次 (num_simulations)，比較 random / greedy / prop 三種策略
  - 計算各策略的平均 success_rate / throughput / energy
  - 自動繪圖並儲存為 .fig 檔（存到 save_path，檔名由 prefix + 指標名稱組成）

可調整參數:
  - task_counts：模擬的任務總數範圍
  - num_simulations：每組任務數的重複次數
  - simulation_time：模擬時間
  - strategies：要比較的策略名稱
  - 系統參數：power.*、cpu_freq.*、num_local_devices / num_edge_servers / num_cloud_servers、channel.local / channel.edge
  - 圖片設定：save_path（圖片路徑）、prefix（不同實驗需修改）

注意事項:
  - deadline 設定在 main.m 最下方的 generate_tasks 函式內，可切換不同註解區塊來改 deadline 公式
  - simulation_time 需大於 100，因為任務到達時間落在 [0, simulation_time - 100]
  - 新增策略時，需同時修改：
    • strategies 陣列
    • run_strategy 裡的 switch
    • 上方 markerStyles與 legendLabels
    • 新策略的 .m 檔必須回傳 success_rate / throughput / energy 三個欄位
  - save_path 若不存在會存圖失敗，需自行先建立資料夾
----------------------------------------------------------------------------------
程式:
  main_dist.m：固定任務數下，統計各層完成任務數、各任務大小完成數，並輸出對應的 success rate / throughput / energy 平均結果

主要功能:
  - 固定任務數 num_tasks_fixed，重複模擬 num_simulations 次
  - 呼叫單一策略 prop，統計 完成任務所在層級（Local/Edge/Cloud） 及 不同大小區間 (2/4/6/8/10 MB) 的完成數
  - 計算該策略的平均 success rate / throughput / energy，並輸出到 Command Window
  - 產生兩張長條圖：
    • 各層完成任務數 (*_layer.fig)
    • 各大小區間完成任務數 (*_size.fig)

可調整參數:
  - num_tasks_fixed：單次模擬的任務總數
  - num_simulations：重複模擬次數
  - simulation_time：模擬總秒數
  - strategy_name：目前寫死為 'prop'，並未針對 random 和 greedy 做調整，因此無法用於他們
  - 圖片輸出：save_path（圖片路徑）、prefix（不同實驗需修改）
  - 系統參數：power.*、cpu_freq.*、num_local_devices / num_edge_servers / num_cloud_servers、channel.local / channel.edge

注意事項:
  - deadline 設定在檔案最下方的 generate_tasks 中，main 與 main_dist 的版本不同，需分開調整與注意
  - simulation_time 需大於 100，因為任務到達時間落在 [0, simulation_time - 100]
  - 要使用的策略 必須回傳欄位：
    • result.assigned_layer：每個任務最終完成所在層（1=Local, 2=Edge, 3=Cloud）
    • result.label：任務最終狀態，程式中使用 STATE_DONE = 3 表示完成
    • 以及 result.success_rate / throughput / energy
  - greedy、random 目前不支援 main_dist：沒有 assigned_layer / label 這類欄位，直接換策略名稱會出錯
  - 任務大小統計區間固定為 5 個桶：2 / 4 / 6 / 8 / 10 MB（由 bin_edges 與 bin_labels 決定）
----------------------------------------------------------------------------------
程式：
  random.m：隨機排程策略（Random Scheduling）

主要功能 / 排程邏輯：
  - 模擬 local / edge / cloud 三層共同排程，同時考慮 CPU 資源與 l2e / e2c 通道數量
  - 在每個時間點，從「已到達且未完成」的任務中，隨機挑選順序嘗試放入 local、再放入 edge、最後放入 cloud
  - 若 e2c 通道不足，符合條件的雲端任務會先經 l2e 傳到 edge，進入 waiting_cloud 佇列等待後續 e2c 空出
  - 任務逾時（deadline 倒數到 0 以下）會標記為丟棄（STATE_DROP），完成則標記為 STATE_DONE
  - 回傳指標包含 success_rate / throughput / energy，同 main 中的結果統計一致

輸入 / 輸出格式：
  - 輸入參數需與 run_strategy 呼叫一致：
    (task_set, power, cpu_freq, num_local, num_edge, num_cloud, simulation_time, channel)
  - task_set 結構需包含欄位：id, size, cycle, deadline, source, arrival_time, delay_edge, delay_cloud（由 main 的 generate_tasks 產生）
  - 回傳 result 欄位：
    • result.success_rate：成功任務數 / 總任務數
    • result.throughput：總完成資料量（以 size 累加）
    • result.energy：總能耗
    • result.label：每個任務最終狀態（1=Drop, 2=Wait, 3=Done）

注意事項：
  - 不支援 main_dist：本程式沒有記錄任務完成所在層級（沒有 assigned_layer），無法直接用在 main_dist 的分層統計
  - compute_power 目前 edge/cloud 使用 power.idle，若之後在主程式定義 power.edge / power.cloud，請同步修改這裡的對應設定
---------------------------------------------------------------------------------
程式：
  greedy.m：貪婪排程策略（Largest-First Scheduling）

主要功能 / 排程邏輯：
  - 同樣模擬 local / edge / cloud 三層，共享 CPU 與通道模型，架構與 random.m 類似
  - 差異在「選任務順序」：
    • Local：在可執行的任務中，依 size 由大到小 排序（同一大小時 index 小者先）
    • Edge：在剩餘任務中，以 size 由大到小優先排入
    • Cloud：在剩餘任務中，以 size 由大到小優先排入，並考慮 l2e + e2c 通道
  - 若 e2c 通道不足，符合條件的雲端任務會先經 l2e 傳到 edge，進入 waiting_cloud 佇列等待後續 e2c 空出
  - 任務逾時（deadline 倒數到 0 以下）會標記為丟棄（STATE_DROP），完成則標記為 STATE_DONE
  - 回傳 success_rate / throughput / energy 與 label，可直接給 main 做統計

輸入 / 輸出格式：
  - 與 random.m 相同：
    greedy(task_set, power, cpu_freq, num_local, num_edge, num_cloud, simulation_time, channel)
  - task_set 結構欄位同 main 的 generate_tasks
  - 回傳 result 欄位：
    • result.success_rate
    • result.throughput
    • result.energy
    • result.label（1=Drop, 2=Wait, 3=Done）

注意事項：
  - 同樣不支援 main_dist：沒有 result.assigned_layer，不能直接用來畫「各層完成數」的圖
  - 排程準則是「size 最大優先」，deadline 只用來檢查是否還有可執行時間（<= 0 就視為逾時）
  - compute_power 目前 edge/cloud 使用 power.idle，若之後在主程式定義 power.edge / power.cloud，請同步修改這裡的對應設定
----------------------------------------------------------------------------------
程式:
  prop.m：論文提出之 TOJTS 策略（Throughput-Oriented Joint-Tier Scheduling）

主要功能 / 排程邏輯:
  - 同時考慮 local / edge / cloud 三層，做「joint-tier + knapsack」排程
  - Local：以 0-1 knapsack 挑選同一 source 上、在 time budget 內可完成的任務
  - Edge：用 knapsack + projected_capacity，同時考慮 edge CPU、各 source 的 l2e 通道數
  - Cloud：用 knapsack + l2e + e2c，e2c 不足時先經 l2e 送到 edge，放入 waiting_cloud 等之後 e2c 空出
  - 任務逾時（deadline 倒數到 0 以下）會標記為丟棄（STATE_DROP），完成則標記為 STATE_DONE
  - VERBOSE 參數（最後一個 varargin）可開啟結束時的 DONE/DROP/WAIT 統計輸出

輸入 / 輸出格式:
  - 呼叫方式：
    prop(task_set, power, cpu_freq, num_local, num_edge, num_cloud, simulation_time, channel)
    或 prop(..., true) 開啟 VERBOSE
  - task_set 結構同 main/main_dist 的 generate_tasks
  - 回傳 result 主要欄位：
    • success_rate、throughput、energy、label（1=Drop, 2=Wait, 3=Done）
    • assigned_layer：0/1/2/3 = 無 / local / edge / cloud
    • completed_by_layer.local / edge / cloud：各層完成任務數
    • size_bin_edges、size_bin_labels、completed_by_size_bins：2/4/6/8/10 MB 各區間完成數

注意事項:
  - 支援 main 與 main_dist：assigned_layer 及 size_bins 就是 main_dist 使用的資訊
  - compute_power 目前 edge/cloud 使用 power.idle，若之後在主程式定義 power.edge / power.cloud，請同步修改這裡的對應設定
---------------------------------------------------------------------------------
程式:
  release_update.m：更新各層裝置上「正在執行中的任務」剩餘時間並釋放資源

主要功能:
  - 針對 release 內所有層（local/edge/cloud）與每台裝置，將任務的 duration 減去本輪經過時間 elapsed
  - 若 duration 減到 0（容許誤差 epsilon 內），視為任務完成，將對應的 required_freq 加回 available.(ly)(j)
  - 尚未完成的任務會被保留在新的 updated 陣列中，寫回 release.(ly){j}

輸入 / 輸出:
  - 輸入：release（各層各裝置上的執行中任務）、available（各層剩餘 CPU 資源）、task_set（目前此版本未修改）、elapsed（本輪時間增量）
  - 輸出：更新後的 release 與 available，task_set 原樣返回

注意事項:
  - epsilon = 1e-10 用來避免浮點誤差導致 duration 變成非常小的負數
  - 函式定義中有 task_set 輸入輸出，但目前程式內沒有使用
--------------------------------------------------------------------------------
程式：
  knapsack01.m：基本 0-1 背包（單一容量約束），local 用

主要功能：
  - 經典 0-1 背包，只有一個容量限制（如單一 CPU cap）
  - values 為每個項目的價值（如任務 size / score），weights 為資源消耗（如 CPU 需求）
  - 內部會對 weights 和 capacity 做縮放與整數化，避免浮點誤差造成 DP 狀態太大或不穩定
  - 回傳 selected 為 1×N logical，表示哪些任務被選入最優組合

注意事項：
  - 若 n == 0 或 capacity <= 0 直接回傳全 false
  - 權重是先除以 scale 再 ceil，容量則是 floor(capacity/scale)，確保不超過實際容量（保守可行）
  - 這個版本只考慮「單一容量」，不考慮 l2e / e2c / 來源數上限
---------------------------------------------------------------------------------
程式：
  knapsack01_with_l2e.m：0-1 背包 + 各來源 l2e 使用上限（Edge 用）

主要功能：
  - 給「單一 edge server」用的 0-1 背包，除了 edge CPU 容量，還要滿足：
    • sum(cpu_weights_i) <= cpu_capacity（edge CPU cap）
    • 每個 source s：∑ x_i <= channel_caps(s)（各來源 l2e 件數上限）
  - 作法是依來源分組，每個來源先做「帶件數上限」的群組 DP，再把所有來源的曲線用 DP 合併
  - 回傳 sel 為 1×N logical，給 prop 的 edge 區塊挑出要丟進 edge 的任務候選

注意事項：
  - values / cpu_weights / source_ids 長度必須一致，source_ids 必須為正整數
  - 權重同樣會做縮放整數化（w_int、capR），避免 DP 維度過大
  - 若所有權重為 0（不吃 CPU），則退化成只看各來源件數上限的「貪婪挑 value 最大」
  - 此函式只處理「單一 edge 裝置」，外層由 prop 依 edge 裝置排序後逐台呼叫
---------------------------------------------------------------------------------
程式：
  knapsack01_with_e2c.m：0-1 背包 + 各來源 l2e 限制 + e2c pool 限制（Cloud 用）

主要功能：
  - 給「單一 cloud server」用的 0-1 背包，限制條件包含：
    • Cloud CPU 容量：sum(cpu_weights_i) <= cpu_capacity
    • 各來源 l2e 件數上限：∑_{src(i)=s} x_i <= l2e_caps(s)
    • e2c 共用 pool 上限：∑ x_i <= K_pool
  - 先對每個來源做「(件數 k, 容量 r) → 最大值」的 DP，得到 g_val(k,r)
  - 再用 2D DP（總件數 t、容量 r）把所有來源合併，並限制 t ≤ K_pool，最後回復出全域最優解
  - 回傳 sel 為 1×N logical，給 prop 的 cloud 區塊決定哪些任務要「同時佔 l2e + e2c + cloud CPU」

注意事項：
  - 若 cpu_capacity = Inf 或所有 cpu_weights = 0，會退化成「只受 l2e + e2c 件數上限的貪婪法」，直接依 values 大小排序挑
  - 同樣使用上取整權重、下取整容量的縮放方式，保證不會超 cap（保守可行）
  - 這個函式只處理「單一 cloud 裝置」，外層由 prop 對不同 cloud 做呼叫（當前只設置 1 台）