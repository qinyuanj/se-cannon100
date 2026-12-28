-- 全父命名空间视图投影环检测：
-- 支持多根（client/common/server）下的 file_level、全部 parent:<prefix>、
-- depth_2_global、depth_3_global 视图枚举，经 Tarjan SCC + 最小反馈边（小 SCC 精确，
-- 大 SCC Eades 贪心）检出全部环，并附带真实文件级因果 require 边与断边建议。
local M = {}

local function edge_key(from, to)
  return from .. "\0" .. to
end

local function sorted_keys(set)
  local out = {}
  for k in pairs(set or {}) do
    out[#out + 1] = k
  end
  table.sort(out)
  return out
end

local function set_count(set)
  local n = 0
  for _ in pairs(set or {}) do n = n + 1 end
  return n
end

local function cmp_edge(a, b)
  if a.from ~= b.from then return a.from < b.from end
  return a.to < b.to
end

local function build_maps(nodes, edges)
  local incoming, outgoing = {}, {}
  for _, id in ipairs(nodes) do
    incoming[id], outgoing[id] = {}, {}
  end
  for _, e in ipairs(edges) do
    incoming[e.to][e.from] = true
    outgoing[e.from][e.to] = true
  end
  return incoming, outgoing
end

local function is_dag(nodes, edges)
  local incoming, outgoing = build_maps(nodes, edges)
  local queue, count = {}, 0
  for _, id in ipairs(nodes) do
    if next(incoming[id]) == nil then
      queue[#queue + 1] = id
    end
  end
  table.sort(queue)
  while #queue > 0 do
    local id = table.remove(queue, 1)
    count = count + 1
    for _, to in ipairs(sorted_keys(outgoing[id])) do
      incoming[to][id] = nil
      if next(incoming[to]) == nil then
        queue[#queue + 1] = to
        table.sort(queue)
      end
    end
  end
  return count == #nodes
end

local function exact_feedback(nodes, edges)
  local removed = {}
  local function choose(start, remaining)
    if remaining == 0 then
      local kept = {}
      for i, e in ipairs(edges) do
        if not removed[i] then kept[#kept + 1] = e end
      end
      if is_dag(nodes, kept) then
        local feedback = {}
        for i, e in ipairs(edges) do
          if removed[i] then feedback[edge_key(e.from, e.to)] = true end
        end
        return feedback
      end
      return nil
    end
    for i = start, #edges - remaining + 1 do
      removed[i] = true
      local result = choose(i + 1, remaining - 1)
      removed[i] = nil
      if result then return result end
    end
    return nil
  end
  for n = 0, #edges do
    local result = choose(1, n)
    if result then return result end
  end
  return {}
end

local function greedy_feedback(nodes, edges)
  local active, left, right = {}, {}, {}
  for _, id in ipairs(nodes) do active[id] = true end
  while next(active) ~= nil do
    local ids = sorted_keys(active)
    local kept = {}
    for _, e in ipairs(edges) do
      if active[e.from] and active[e.to] then kept[#kept + 1] = e end
    end
    local incoming, outgoing = build_maps(ids, kept)
    local id, sink
    for _, cand in ipairs(ids) do
      if next(incoming[cand]) == nil then
        id = cand
        break
      end
    end
    if not id then
      for _, cand in ipairs(ids) do
        if next(outgoing[cand]) == nil then
          id, sink = cand, true
          break
        end
      end
    end
    if not id then
      local best = -math.huge
      for _, cand in ipairs(ids) do
        local diff = set_count(outgoing[cand]) - set_count(incoming[cand])
        if diff >= best then
          id, best = cand, diff
        end
      end
    end
    local side = sink and right or left
    side[#side + 1] = id
    active[id] = nil
  end
  for i = #right, 1, -1 do left[#left + 1] = right[i] end
  local position, feedback = {}, {}
  for i, id in ipairs(left) do position[id] = i end
  for _, e in ipairs(edges) do
    if position[e.from] >= position[e.to] then
      feedback[edge_key(e.from, e.to)] = true
    end
  end
  return feedback
end

local function shortest_path(outgoing, start, goal)
  local queue, seen = { { start } }, { [start] = true }
  while #queue > 0 do
    local path = table.remove(queue, 1)
    local id = path[#path]
    if id == goal then return path end
    for _, to in ipairs(sorted_keys(outgoing[id])) do
      if not seen[to] then
        seen[to] = true
        local next_path = { table.unpack(path) }
        next_path[#next_path + 1] = to
        queue[#queue + 1] = next_path
      end
    end
  end
  return nil
end

--- Tarjan 强连通分量：返回全部节点数 > 1 的 SCC（确定性升序）。
function M.tarjan_scc(nodes, links)
  local index_of, low, on_stack, stack = {}, {}, {}, {}
  local components = {}
  local counter = 0

  local function strongconnect(node)
    counter = counter + 1
    index_of[node] = counter
    low[node] = counter
    stack[#stack + 1] = node
    on_stack[node] = true
    for _, to in ipairs(links[node] or {}) do
      if index_of[to] == nil then
        strongconnect(to)
        low[node] = math.min(low[node], low[to])
      elseif on_stack[to] then
        low[node] = math.min(low[node], index_of[to])
      end
    end
    if low[node] == index_of[node] then
      local component = {}
      repeat
        local member = stack[#stack]
        stack[#stack] = nil
        on_stack[member] = false
        component[#component + 1] = member
      until member == node
      if #component > 1 then
        table.sort(component)
        components[#components + 1] = component
      end
    end
  end

  for _, id in ipairs(nodes) do
    if index_of[id] == nil then
      strongconnect(id)
    end
  end
  table.sort(components, function(a, b) return a[1] < b[1] end)
  return components
end

--- 对单个 SCC 计算最小反馈边集与对应的最短闭合环路径。
function M.analyze_component(component, links)
  local members = {}
  for _, id in ipairs(component) do members[id] = true end

  local internal = {}
  for _, from in ipairs(component) do
    for _, to in ipairs(links[from] or {}) do
      if members[to] and from ~= to then
        internal[#internal + 1] = { from = from, to = to }
      end
    end
  end
  table.sort(internal, cmp_edge)

  local feedback_set = (#component <= 8 and #internal <= 12)
    and exact_feedback(component, internal)
    or greedy_feedback(component, internal)

  local kept, feedback_edges = {}, {}
  for _, e in ipairs(internal) do
    if feedback_set[edge_key(e.from, e.to)] then
      feedback_edges[#feedback_edges + 1] = e
    else
      kept[#kept + 1] = e
    end
  end

  local _, outgoing = build_maps(component, kept)
  local paths, seen = {}, {}
  for _, e in ipairs(feedback_edges) do
    local path = shortest_path(outgoing, e.to, e.from)
    if path then
      table.insert(path, 1, e.from)
      local sig = table.concat(path, "\0")
      if not seen[sig] then
        seen[sig] = true
        paths[#paths + 1] = path
      end
    end
  end
  if #paths == 0 and #feedback_edges > 0 then
    local _, full_out = build_maps(component, internal)
    local first = feedback_edges[1]
    local path = shortest_path(full_out, first.to, first.from)
    if path then
      table.insert(path, 1, first.from)
      paths[#paths + 1] = path
    end
  end
  return feedback_edges, paths
end

local function split_segments(id)
  local segs = {}
  for seg in id:gmatch("[^.]+") do segs[#segs + 1] = seg end
  return segs
end

local function prefix_of_depth(segs, depth)
  local limit = math.min(#segs, depth)
  return table.concat(segs, ".", 1, limit)
end

local function build_views(sorted_modules)
  local views = {}

  -- 1. 文件级视图
  local file_map = {}
  for _, id in ipairs(sorted_modules) do file_map[id] = id end
  views[#views + 1] = { name = "file_level", map = file_map }

  -- 2. 所有存在的父命名空间视图 parent:<prefix>（含多根 client/common/server 及更深父命名空间）
  local parent_prefixes = {}
  local segs_by_id = {}
  for _, id in ipairs(sorted_modules) do
    local segs = split_segments(id)
    segs_by_id[id] = segs
    local acc = ""
    for i = 1, #segs - 1 do
      acc = acc == "" and segs[i] or (acc .. "." .. segs[i])
      parent_prefixes[acc] = true
    end
  end
  for _, prefix in ipairs(sorted_keys(parent_prefixes)) do
    local pfx_dot = prefix .. "."
    local pmap = {}
    for _, id in ipairs(sorted_modules) do
      if id:sub(1, #pfx_dot) == pfx_dot then
        local rest = id:sub(#pfx_dot + 1)
        local child = rest:match("^[^.]+")
        if child then
          pmap[id] = pfx_dot .. child
        end
      end
    end
    views[#views + 1] = { name = "parent:" .. prefix, map = pmap }
  end

  -- 3. 全局深度折叠视图 depth_2_global / depth_3_global
  for _, depth in ipairs({ 2, 3 }) do
    local dmap = {}
    for _, id in ipairs(sorted_modules) do
      dmap[id] = prefix_of_depth(segs_by_id[id], depth)
    end
    views[#views + 1] = { name = "depth_" .. tostring(depth) .. "_global", map = dmap }
  end

  return views
end

--- 对全视图枚举检测投影环，返回结构化环列表（含最小反馈边建议与真实文件级因果 require 边）。
function M.detect_all(modules, internal_edges)
  local sorted_modules, known = {}, {}
  for _, id in ipairs(modules or {}) do
    if not known[id] then
      known[id] = true
      sorted_modules[#sorted_modules + 1] = id
    end
  end
  table.sort(sorted_modules)

  local edges = {}
  for _, e in ipairs(internal_edges or {}) do
    if known[e.from] and known[e.to] and e.from ~= e.to then
      edges[#edges + 1] = { from = e.from, to = e.to }
    end
  end
  table.sort(edges, cmp_edge)

  local views = build_views(sorted_modules)
  local results = {}

  for _, view in ipairs(views) do
    local node_set, projected, causal_by_proj = {}, {}, {}
    for _, proj in pairs(view.map) do
      node_set[proj] = true
    end
    for _, e in ipairs(edges) do
      local pf, pt = view.map[e.from], view.map[e.to]
      if pf and pt and pf ~= pt then
        projected[pf] = projected[pf] or {}
        projected[pf][pt] = true
        local k = edge_key(pf, pt)
        causal_by_proj[k] = causal_by_proj[k] or {}
        causal_by_proj[k][#causal_by_proj[k] + 1] = {
          from = e.from,
          to = e.to,
          projected_from = pf,
          projected_to = pt,
        }
      end
    end

    local nodes = sorted_keys(node_set)
    local links = {}
    for _, from in ipairs(nodes) do
      links[from] = sorted_keys(projected[from])
    end

    local components = M.tarjan_scc(nodes, links)
    for _, component in ipairs(components) do
      local members = {}
      for _, id in ipairs(component) do members[id] = true end

      local fb_raw, paths = M.analyze_component(component, links)
      local feedback_edges = {}
      for _, fb in ipairs(fb_raw) do
        local file_edges = {}
        for _, ce in ipairs(causal_by_proj[edge_key(fb.from, fb.to)] or {}) do
          file_edges[#file_edges + 1] = { from = ce.from, to = ce.to }
        end
        table.sort(file_edges, cmp_edge)
        feedback_edges[#feedback_edges + 1] = {
          from = fb.from,
          to = fb.to,
          file_edges = file_edges,
        }
      end

      local causal_edges, seen_causal = {}, {}
      for _, from in ipairs(component) do
        for _, to in ipairs(links[from] or {}) do
          if members[to] then
            for _, ce in ipairs(causal_by_proj[edge_key(from, to)] or {}) do
              local ck = edge_key(ce.from, ce.to)
              if not seen_causal[ck] then
                seen_causal[ck] = true
                causal_edges[#causal_edges + 1] = ce
              end
            end
          end
        end
      end
      table.sort(causal_edges, cmp_edge)

      local primary_path = paths[1]
      local cycle_str
      if primary_path then
        cycle_str = table.concat(primary_path, "->")
      else
        cycle_str = table.concat(component, "->") .. "->" .. component[1]
      end

      results[#results + 1] = {
        view = view.name,
        nodes = component,
        cycle = cycle_str,
        paths = paths,
        feedback_edges = feedback_edges,
        causal_edges = causal_edges,
      }
    end
  end

  return results
end

return M
