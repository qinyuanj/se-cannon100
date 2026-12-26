-- 本次只按原有注册顺序派发，中途断开的监听立即失效，新监听等下一次派发。
return function()
  local listeners = {}
  local event = { registrations = 0 }
  function event:listener_count() return #listeners end
  function event:Connect(callback)
    local connection = { callback = callback }
    self.registrations = self.registrations + 1
    listeners[#listeners + 1] = connection
    function connection.Disconnect()
      connection.callback = nil
      for index, current in ipairs(listeners) do
        if current == connection then
          table.remove(listeners, index)
          break
        end
      end
    end
    return connection
  end
  function event:emit(...)
    local snapshot = { table.unpack(listeners) }
    for _, connection in ipairs(snapshot) do
      if connection.callback then connection.callback(...) end
    end
  end
  event.Fire = event.emit
  return event
end
