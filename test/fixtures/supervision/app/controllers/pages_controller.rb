class PagesController < ApplicationController
  def pid
    render plain: Rusp::Native.rusp_getpid.to_s
  end

  # A worker dies of a segmentation fault.
  def crash
    SvCrash.sv_segfault
    render plain: "unreachable"
  end

  # Dynamic children: /rooms/start?id=a&arg=x, /rooms/stop?id=a, /rooms/list, /rooms/has?id=a
  def room_start
    ref = Rusp.supervisor.start_child(:rooms, params[:id].to_s, arg: params[:arg].to_s)
    render plain: "#{ref.os_pid} #{ref.created ? "created" : "existing"}"
  rescue Rusp::SupervisionError => e
    render plain: e.message, status: 409
  end

  def room_stop
    render plain: Rusp.supervisor.stop_child(:rooms, params[:id].to_s) ? "stopped" : "none"
  end

  def room_list
    render plain: Rusp.supervisor.children(:rooms).join(",")
  end

  def room_has
    render plain: Rusp.supervisor.child?(:rooms, params[:id].to_s) ? "yes" : "no"
  end

  # An invariant broke: the worker crashes on purpose (let it crash).
  def crash_loop
    Rusp.crash!("test: an invariant broke")
    render plain: "unreachable"
  end

  # Blocks the worker's loop (a stuck request) in a loop that spins.
  def stall
    t0 = Rusp::Native.rusp_now_ms
    ms = params[:ms].to_s.to_i
    n = 0
    while Rusp::Native.rusp_now_ms - t0 < ms
      n += 1
    end
    render plain: n.to_s
  end

  # A request that is CPU-heavy but legitimate: a password hash.
  def pwhash
    render plain: Rusp::BCrypt.create("correct horse battery staple", cost: params[:cost].to_s.to_i)
  end

  # A request that fails (500).
  def boom
    raise ArgumentError, "boom"
  end

  # A request whose body fails after its head went out: the exception
  # escapes the request's rescue (counted in the worker's error budget).
  def escape
    render plain: ""
    @response.stream = SvFailingStream.new
  end

  # This worker's descriptor limit, lowered to its open descriptors plus
  # `room` (the tests of a worker short of descriptors): answers its pid.
  def nofile
    open = Rusp::ElasticNative.rusp_fd_open
    SvCrash.sv_set_nofile(open + params[:room].to_s.to_i)
    render plain: Rusp::Native.rusp_getpid.to_s
  end

  # Holds `mb` megabytes in this worker.
  def hog
    $sv_hog = "x" * (params[:mb].to_s.to_i * 1024 * 1024)
    render plain: $sv_hog.bytesize.to_s
  end

  def items
    render plain: Item.count.to_s
  end
end
