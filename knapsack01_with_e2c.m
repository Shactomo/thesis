function sel = knapsack01_with_e2c(values, cpu_weights, cpu_capacity, source_ids, l2e_caps, K_pool)
%KNAPSACK01_WITH_E2C
% 全域 0/1 背包（單一 cloud 裝置）+ 各來源 l2e 件數上限 + e2c 共用 pool 件數上限
%
% maximize sum(values_i)
% s.t.
%   (1) sum(cpu_weights_i) <= cpu_capacity          （cloud 計算 cap）
%   (2) for each source s: ∑_{i:src(i)=s} x_i <= l2e_caps(s)   （每來源 l2e 件數上限）
%   (3) ∑_i x_i <= K_pool                                    （e2c 共用 pool 件數上限）
%   (4) x_i ∈ {0,1}
%
%   values       : 1xN 或 Nx1         — 任務價值
%   cpu_weights  : 1xN 或 Nx1         — 在 cloud 的運算量（頻率或等價度量）
%   cpu_capacity : 標量                — cloud 可用運算資源 cap
%   source_ids   : 1xN 或 Nx1         — 任務來源 local 索引（正整數）
%   l2e_caps     : 1xS 或 Sx1         — 各來源當下 l2e 殘量（每來源件數上限；可含 Inf）
%   K_pool       : 標量                — e2c 共用 pool 可同時受理的件數上限（可為 Inf）
%
% 回傳：
%   sel    : 1xN logical — true 表示該任務被選中
%
% 解法概要：
%   1) 權重離散化（權重上取整、cap 下取整）確保不超 cap（保守可行）。
%   2) 來源內 DP：g_val(k, r) = 在「恰好 k 件、容量 r」下的最大值（k ≤ l2e_caps(s)）。
%   3) 全域 2D DP（件數 t、容量 r）：合併各來源的 g_val，並限制總件數 t ≤ K_pool。
%   4) 復原最優集合。
%
% 特例：
%   - 若 cpu_capacity = Inf：退化為「從所有來源在各自 l2e 上限內挑、但總件數 ≤ K_pool」，
%     無 cap 限制時的最優可用「依 value 由大到小的貪婪選擇」解決（此為 uniform + partition
%     matroid 交集，貪婪可得最優）。
%   - 若所有 cpu_weights=0：同上，亦可用貪婪（僅受件數上限約束）。

    values      = values(:).';
    cpu_weights = cpu_weights(:).';
    source_ids  = source_ids(:).';
    l2e_caps    = l2e_caps(:).';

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

    % ---------- 特例：無 cap（或全重為 0）時的貪婪最優 ----------
    if isinf(cpu_capacity) || all(~isfinite(cpu_weights) | cpu_weights==0)
        uniq_src = unique(source_ids);
        % 可用件數上限：各來源與 e2c pool 的交集
        K_eff = K_pool;
        if ~isinf(K_eff)
            K_eff = max(0, floor(K_eff));
        end
        % 收集所有候選（受每來源上限與總件數上限）
        take = false(1, N);
        % 先依 value 由大到小排序
        [~, ord_global] = sort(values, 'descend');
        % 來源已用件數
        src_used = containers.Map('KeyType','double','ValueType','double');
        for s = uniq_src
            src_used(s) = 0;
        end
        total_used = 0;

        for jj = ord_global
            s = source_ids(jj);
            cap_s = 0;
            if s <= numel(l2e_caps), cap_s = l2e_caps(s); end
            if isinf(cap_s), cap_s = inf; else, cap_s = max(0, floor(cap_s)); end

            if total_used < K_eff || isinf(K_eff)
                used_s = src_used(s);
                if isinf(cap_s) || used_s < cap_s
                    take(jj) = true;
                    src_used(s) = used_s + 1;
                    total_used  = total_used + 1;
                end
            end
            if ~isinf(K_eff) && total_used >= K_eff
                break;
            end
        end

        sel    = take;
        return;
    end

    % ---------- 權重離散化（上取整；容量下取整） ----------
    w = cpu_weights;
    w(~isfinite(w)) = 0;
    w = max(w, 0);
    posw = w(w > 0);
    if isempty(posw)
        % 退化：與上面的貪婪相同（cap 不再具作用）
        uniq_src = unique(source_ids);
        K_eff = K_pool; if ~isinf(K_eff), K_eff = max(0, floor(K_eff)); end
        take = false(1, N);
        [~, ord_global] = sort(values, 'descend');
        src_used = containers.Map('KeyType','double','ValueType','double');
        for s = uniq_src, src_used(s) = 0; end
        total_used = 0;
        for jj = ord_global
            s = source_ids(jj);
            cap_s = 0;
            if s <= numel(l2e_caps), cap_s = l2e_caps(s); end
            if isinf(cap_s), cap_s = inf; else, cap_s = max(0, floor(cap_s)); end
            if total_used < K_eff || isinf(K_eff)
                used_s = src_used(s);
                if isinf(cap_s) || used_s < cap_s
                    take(jj) = true;
                    src_used(s) = used_s + 1;
                    total_used  = total_used + 1;
                end
            end
            if ~isinf(K_eff) && total_used >= K_eff, break; end
        end
        sel    = take;
        return;
    end

    wmin  = min(posw);
    order = floor(log10(wmin));
    scale = 10^(order - 1);
    if ~isfinite(scale) || scale <= 0
        scale = wmin;
    end

    w_int = ceil(w / scale);
    capR  = floor(cpu_capacity / scale);
    fix0  = (w > 0) & (w_int == 0);
    w_int(fix0) = 1;
    capR = max(0, capR);

    % e2c pool 上限有效值
    if isinf(K_pool)
        % 上限可視為所有 l2e 上限和
        uniq_src = unique(source_ids);
        sum_cap = 0;
        for s = uniq_src
            cap_s = 0;
            if s <= numel(l2e_caps), cap_s = l2e_caps(s); end
            if isinf(cap_s), cap_s = sum(source_ids==s); end
            sum_cap = sum_cap + max(0, floor(cap_s));
        end
        K_eff = sum_cap;
    else
        K_eff = max(0, floor(K_pool));
    end
    K_eff = min(K_eff, N); % 不會超過 N

    % ---------- 來源內 DP：g_val_s(k, r)（恰好 k 件） ----------
    uniq_src = unique(source_ids);
    S = numel(uniq_src);

    % 每來源：g_val_s{k}(1 x capR+1)，g_items_s{k}{r+1} 保存集合
    group_gval   = cell(1, S);   % cell of (cap_s+1) x (capR+1)
    group_gitems = cell(1, S);   % cell mirror for items

    for gi = 1:S
        s = uniq_src(gi);
        idxs = find(source_ids == s);
        m = numel(idxs);

        cap_s = 0;
        if s <= numel(l2e_caps), cap_s = l2e_caps(s); end
        if isinf(cap_s), cap_s = m; else, cap_s = max(0, min(m, floor(cap_s))); end

        % 初始化
        g_val   = -inf(cap_s+1, capR+1);
        g_items = cell (cap_s+1, capR+1);
        g_val(1, :) = 0;
        for r = 1:capR+1
            g_items{1, r} = int32([]);  % 恰好 0 件
        end

        % 逐任務更新
        for t = 1:m
            j  = idxs(t);
            wj = w_int(j);
            vj = values(j);

            if wj > 0
                for kcnt = cap_s:-1:1
                    for r = capR:-1:wj
                        prev = g_val(kcnt, r-wj+1);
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
                % w=0：平移件數，不吃容量
                for kcnt = cap_s:-1:1
                    prev = g_val(kcnt, :);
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

        group_gval{gi}   = g_val;
        group_gitems{gi} = g_items;
    end

    % ---------- 全域 2D DP：dp_val(t, r)，t=總件數、r=總容量 ----------
    dp_val   = -inf(K_eff+1, capR+1);
    dp_items = cell (K_eff+1, capR+1);
    % t=0：任意 r 均可視為 0 值空集合（方便合併）
    dp_val(1, :) = 0;
    for r = 1:capR+1
        dp_items{1, r} = int32([]);
    end

    for gi = 1:S
        g_val   = group_gval{gi};
        g_items = group_gitems{gi};
        cap_s   = size(g_val, 1) - 1; % 最大件數

        new_val   = -inf(K_eff+1, capR+1);
        new_items = cell (K_eff+1, capR+1);

        for t = 0:K_eff
            for r = 0:capR
                basev = dp_val(t+1, r+1);
                if isinf(basev), continue; end
                base_items = dp_items{t+1, r+1};

                % 從此來源拿 k 件（0..cap_s），耗用 x 容量（0..capR-r）
                max_x = capR - r;
                for kcnt = 0:min(cap_s, K_eff - t)
                    % g_val(kcnt+1, x+1) 已含恰好 kcnt 件的最佳
                    % 逐 x 合併
                    % 為了效率，可在此做小優化：跳過全 -inf 的列
                    row = g_val(kcnt+1, 1:max_x+1);
                    if all(isinf(row)), continue; end
                    for x = 0:max_x
                        gv = g_val(kcnt+1, x+1);
                        if isinf(gv), continue; end
                        cand = basev + gv;
                        T = t + kcnt; R = r + x;
                        if cand > new_val(T+1, R+1)
                            new_val(T+1, R+1)   = cand;
                            new_items{T+1, R+1} = [base_items, g_items{kcnt+1, x+1}];
                        end
                    end
                end
            end
        end

        dp_val   = new_val;
        dp_items = new_items;
    end

    % ---------- 復原解：在 t ≤ K_eff, r ≤ capR 中找最大 ----------
    best_v = -inf; best_t = 0; best_r = 0;
    for t = 0:K_eff
        [bv, ridx] = max(dp_val(t+1, :));
        if bv > best_v
            best_v = bv; best_t = t; best_r = ridx-1;
        end
    end
    chosen = dp_items{best_t+1, best_r+1};
    if ~isempty(chosen)
        sel(double(chosen)) = true;
    end
end
