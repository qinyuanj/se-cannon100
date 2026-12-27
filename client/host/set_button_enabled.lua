-- SE 中重新启用曾禁用的按钮后，TouchEnabled 仍可能为 false。
return function(button, enabled)
  button.Disabled = not enabled
  button.TouchEnabled = enabled
end
