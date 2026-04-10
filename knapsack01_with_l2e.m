function sel = knapsack01_with_l2e(values, cpu_weights, cpu_capacity, source_ids, channel_caps)
%KNAPSACK01_WITH_L2E  全域 0/1 背包（單一 edge server）+ 各來源 l2e 件數上限
%
% 目標：maximize sum(values_i)
% subject to:
%   (1) sum(cpu_weights_i) <= cpu_capacity          （edge CPU 容量）
%   (2) for each source s: ∑_{i:src(i)=s} x_i <= channel_caps(s)   （各本地來源的 l2e 併發上限）
%   (3) x_i ∈ {0,1}
%
%   values       : 1xN 或 Nx1  — 每個任務的價值（建議用 size 或加權得分）
%   cpu_weights  : 1xN 或 Nx1  — 每個任務在 edge 需佔用的「即時運算頻率」（或等價權重）
%   cpu_capacity : 標量         — 此 edge 當前的可用運算容量
%   source_ids   : 1xN 或 Nx1  — 每個任務的來源 local 編號（正整數）
%   channel_caps : 1xS 或 Sx1  — 各來源可同時上傳到 edge 的數量上限（可含 Inf；缺值視為 0）
%
% 回傳：
%   sel          : 1xN logical — true 表示該任務被選入本次 edge 的最優組合
%
% 解法概要（全域最優）：
%   1) 將任務依來源分組；每個來源 s 內先做「帶件數限制的 0/1 群組 DP」
%      → 得到該來源在容量 r=0..capR 下的「最佳價值」與「對應項目集合」。
%   2) 將所有來源的「群組曲線」做類卷積式的 DP 合併
%      → 在全域 CPU 容量 capR 下求出全域最佳值與對應的任務集合。
%   3) 將離散化尺度控制在不低估容量的前提下降低狀態數（對權重向上取整，容量向下取整）。
%
% 注意：
%   - 本函式只針對「單一 edge device」的最佳填充（你在外層會對不同 edge 排序、逐台塞）。
%   - 若 cpu_capacity = Inf，則僅受各來源 cap 限制 → 各來源取 value 最高的 cap_s 個即可（O(N log N)）。
%   - 權重允許為 0（例如瞬時可排入 pending、或估算下不吃當下 CPU），仍受件數上限。
%
% 時間/空間複雜度（離散後 capR 為容量格數，S 為來源數）：
%   - 每來源群組 DP：約 O(m_s * cap_s * capR)
%   - 合併 S 個來源：約 O(S * capR^2)
%   若 capR 很大，建議外層先做過濾（例如只丟入可能在門檻內的候選）以控制狀態數。

    values       = values(:).';
    cpu_weights  = cpu_weights(:).';
    source_ids   = source_ids(:).';
    channel_caps = channel_caps(:).';

    N = numel(values);
    sel = false(1, N);
    if N == 0
        return;
    end
    assert(numel(cpu_weights)==N, 'cpu_weights 長度需等於 values');
    assert(numel(source_ids)==N,  'source_ids 長度需等於 values');
    assert(~any(source_ids < 1),  'source_ids 必須為正整數索引');
    assert(all(isfinite(values)),      'values 不可含 Inf/NaN');
    assert(all(isfinite(cpu_weights) | (cpu_weights==Inf)), 'cpu_weights 不可含 NaN');

    % ---------- 權重離散化：不低估用量（權重上取整；容量下取整） ----------
    w = cpu_weights;
    w(~isfinite(w)) = 0;      % 若有人給 Inf 代表不吃當下 CPU → 當作 0
    w = max(w, 0);
    posw = w(w > 0);
    if isempty(posw)
        % 全部權重為 0 → 只受各來源 cap 限制
        uniq_src = unique(source_ids);
        for s = uniq_src
            idxs = find(source_ids == s);
            cap_s = 0;
            if s <= numel(channel_caps), cap_s = channel_caps(s); end
            if isinf(cap_s), cap_s = numel(idxs);
            else,            cap_s = max(0, min(numel(idxs), floor(cap_s)));
            end
            if cap_s <= 0, continue; end
            [~, ord] = sort(values(idxs), 'descend');
            take = idxs(ord(1:min(cap_s, numel(ord))));
            sel(take) = true;
        end
        return;
    end

    wmin  = min(posw);
    order = floor(log10(wmin));
    scale = 10^(order - 1);
    if ~isfinite(scale) || scale <= 0
        scale = wmin; % 保底
    end

    w_int = ceil(w / scale);
    capR  = floor(cpu_capacity / scale);
    fix0  = (w > 0) & (w_int == 0);
    w_int(fix0) = 1;
    capR = max(0, capR);

    % ---------- 依來源分組，先做「來源內最佳曲線（帶件數上限）」 ----------
    uniq_src = unique(source_ids);
    S = numel(uniq_src);

    group_best_val   = cell(1, S);  % 每來源在 r=0..capR 的最佳價值
    group_best_items = cell(1, S);  % 對應項目集合（原索引）

    for gi = 1:S
        s = uniq_src(gi);
        idxs = find(source_ids == s);   % 來源 s 的任務索引
        m = numel(idxs);

        % l2e cap
        cap_s = 0;
        if s <= numel(channel_caps), cap_s = channel_caps(s); end
        if isinf(cap_s), cap_s = m; else, cap_s = max(0, min(m, floor(cap_s))); end

        if m == 0 || cap_s == 0
            group_best_val{gi}   = zeros(1, capR+1);
            group_best_items{gi} = repmat({int32([])}, 1, capR+1);
            continue;
        end

        % g_val(k+1, r+1) = 用「恰好 k 件」在容量 r（0..capR）下的最佳價值
        g_val   = -inf(cap_s+1, capR+1);
        g_items = cell (cap_s+1, capR+1);
        g_val(1, :) = 0;
        for r = 1:capR+1
            g_items{1, r} = int32([]);  % k=0 → 空集合
        end

        for t = 1:m
            j  = idxs(t);
            wj = w_int(j);
            vj = values(j);

            % 先處理 wj > 0 的標準 0/1 更新（含件數維）
            if wj > 0
                for kcnt = cap_s:-1:1
                    for r = capR:-1:wj
                        prev = g_val(kcnt, r-wj+1); % 來自 k-1 件、容量 r-wj
                        if ~isinf(prev)
                            cand = prev + vj;
                            if cand > g_val(kcnt+1, r+1)
                                g_val(kcnt+1, r+1)   = cand;
                                g_items{kcnt+1, r+1} = [g_items{kcnt, r-wj+1}, int32(j)];
                            end
                        end
                    end
                end
            else
                % wj = 0：不吃容量，但受件數限制（一次性平移所有 r）
                for kcnt = cap_s:-1:1
                    prev = g_val(kcnt, :);      % 1 x (capR+1)
                    cand = prev + vj;
                    imp  = cand > g_val(kcnt+1, :);
                    if any(imp)
                        g_val(kcnt+1, imp) = cand(imp);
                        rr = find(imp);
                        for rrid = rr
                            g_items{kcnt+1, rrid} = [g_items{kcnt, rrid}, int32(j)];
                        end
                    end
                end
            end
        end

        % 將「恰好 k 件」的表，壓成「最多 cap_s 件」的最佳曲線（每個 r 取 k=0..cap_s 的最大值）
        best_val = -inf(1, capR+1);
        best_itm = cell(1, capR+1);
        for r = 0:capR
            [bv, bk] = max(g_val(:, r+1)); % bk=1..cap_s+1 -> k=bk-1
            if isinf(bv)
                best_val(r+1) = 0;
                best_itm{r+1} = int32([]);
            else
                best_val(r+1) = bv;
                best_itm{r+1} = g_items{bk, r+1};
            end
        end

        group_best_val{gi}   = best_val;
        group_best_items{gi} = best_itm;
    end

    % ---------- 全來源合併：卷積式 DP（容量維） ----------
    dp_val   = -inf(1, capR+1);
    dp_items = cell(1, capR+1);
    dp_val(1)   = 0;            % r=0
    dp_items{1} = int32([]);

    for gi = 1:S
        best_val = group_best_val{gi};
        best_itm = group_best_items{gi};

        new_val   = -inf(1, capR+1);
        new_items = cell(1, capR+1);

        for r = 0:capR
            basev = dp_val(r+1);
            if isinf(basev), continue; end
            base_items = dp_items{r+1};

            maxx = capR - r; % 從本來源再吃 x 單位容量
            % 做「容量曲線 + 容量曲線」的最短摺積（最大化）
            for x = 0:maxx
                cand = basev + best_val(x+1);
                if cand > new_val(r+x+1)
                    new_val(r+x+1)   = cand;
                    new_items{r+x+1} = [base_items, best_itm{x+1}];
                end
            end
        end

        dp_val   = new_val;
        dp_items = new_items;
    end

    % ---------- 復原解 ----------
    [~, ridx] = max(dp_val);        % 取最佳容量點
    chosen = dp_items{ridx};
    if ~isempty(chosen)
        sel(double(chosen)) = true; % int32 索引轉回
    end
end
