class PagesController < ApplicationController
  def pid
    render plain: Rusp::Native.rusp_getpid.to_s
  end

  # A worker dies of a segmentation fault.
  def crash
    SvCrash.sv_segfault
    render plain: "unreachable"
  end

  def items
    render plain: Item.count.to_s
  end
end
