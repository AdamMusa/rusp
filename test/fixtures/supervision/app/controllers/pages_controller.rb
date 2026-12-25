class PagesController < ApplicationController
  def pid
    render plain: Rusp::Native.rusp_getpid.to_s
  end

  def items
    render plain: Item.count.to_s
  end
end
