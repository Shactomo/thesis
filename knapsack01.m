function selected = knapsack01(values, weights, capacity)
    % knapsack01 - 0-1 背包解法，回傳被選中的項目索引邏輯值
    % values: 任務分數（如 priority）
    % weights: 任務資源大小（如 size）
    % capacity: 背包可用總資源
    
    n = length(values);
    if n == 0 || capacity <= 0
        selected = false(1, n);
        return;
    end
    
    % 計算每個 weight 的 10 進位尾數 0 數量
    zero_trailing = @(x) length(regexp(num2str(x, '%.0f'), '0*$'));
    zero_counts = arrayfun(zero_trailing, weights);
    
    % 找出尾數 0 最少的那個 weight
    [~, idx] = min(zero_counts);
    reference = weights(idx);
    
    % 用這個 ref_w 來決定 scale
    order = floor(log10(reference));
    scale = 10^(order - 1);  % 避免太大，讓精度提升
    
    % 建立整數化 weight 與容量
    w_int = ceil(weights / scale);
    C = floor(capacity / scale);
    
    % 動態規劃表格初始化
    K = zeros(n+1, C+1);
    
    % 填表
    for i = 1:n
        for w = 0:C
            if w_int(i) <= w
                K(i+1,w+1) = max(K(i,w+1), K(i,w+1-w_int(i)) + values(i));
            else
                K(i+1,w+1) = K(i,w+1);
            end
        end
    end
    
    % 回推解答（哪幾個被選）
    selected = false(1, n);
    w = C;
    for i = n:-1:1
        if K(i+1,w+1) ~= K(i,w+1)
            selected(i) = true;
            w = w - w_int(i);
        end
    end
end
