% 根據 elapsed 更新每筆 release 佇列任務的剩餘 duration
function [release, available, task_set] = release_update(release, available, task_set, elapsed)
    layers = fieldnames(release);
    epsilon = 1e-10; % 防呆數
    for i = 1:numel(layers)
        ly = layers{i};
        for j = 1:numel(release.(ly))
            arr = release.(ly){j};
            if isempty(arr), continue; end % 無任務在跑，直接進入下一台 j
            updated = struct('id', {}, 'duration', {}, 'required_freq', {});
            for r = 1:numel(arr)
                item = arr(r);
                item.duration = max(item.duration - elapsed, 0);
                if item.duration <= epsilon
                    % 任務完成，返還資源
                    available.(ly)(j) = available.(ly)(j) + item.required_freq;
                else
                    % 任務仍在執行中，保留剩餘 duration
                    updated(end+1) = item;
                end
            end
            % disp(updated)
            release.(ly){j} = updated;
        end
    end
end