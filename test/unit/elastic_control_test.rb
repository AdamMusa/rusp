# The elastic controller (Rusp::ElasticControl, lib/rusp/server/elastic.rb)
# on a board of its own, tick by tick: the loads, CPU shares and work
# counters the workers would publish are written here, and what the
# controller decides is read back from the board.
class ElasticControlTest < Rusp::TestCase
  WORKERS = 4

  # A fresh board of WORKERS workers, one active, all of them available.
  def board
    base = Rusp::ElasticNative.rusp_el_create(WORKERS, 1)
    assert base != 0, "the board is mapped"
    $rusp_el_base = base
    $rusp_el_workers = WORKERS
    $rusp_el_pinned = false
    j = 0
    while j < WORKERS
      Rusp::ElasticNative.rusp_el_set_accepting(base, j, 1)
      j += 1
    end
    @work = [0, 0, 0, 0]
    base
  end

  def done
    $rusp_el_base = 0
    $rusp_el_workers = 0
  end

  # One tick at `now`: every active worker saturated and starved of a core
  # (load 1000 permille, runnable without one for 400), the others idle;
  # the active ones together did `rate` units of work a second.
  def tick(ctl, base, now, rate)
    tick_at(ctl, base, now, rate, 1000, 400)
  end

  # The same with the active workers' load and runnable-without-a-core
  # share (permille) given.
  def tick_at(ctl, base, now, rate, load, run)
    k = Rusp::ElasticNative.rusp_el_active(base)
    j = 0
    while j < WORKERS
      on = j < k
      @work[j] += on ? rate / 10 / k : 0
      Rusp::ElasticNative.rusp_el_publish(base, j, on ? load : 0, 0, 0, @work[j])
      Rusp::ElasticNative.rusp_el_set_cpu(base, j, on ? (load > 600 ? 600 : load) : 0)
      Rusp::ElasticNative.rusp_el_set_run(base, j, on ? run : 0)
      j += 1
    end
    ctl.tick(now)
    Rusp::ElasticNative.rusp_el_active(base)
  end

  # Saturated and starved at 80,000/s on one worker: a probe to every
  # worker; the rate falls during it, so it is undone. Answers the time of
  # the undo.
  def probe_and_undo(ctl, base)
    now = 10_000
    k = 1
    while k == 1 && now < 12_000
      now += 100
      k = tick(ctl, base, now, 80_000)
    end
    assert_equal WORKERS, k, "a starved, saturated worker is joined by every worker"
    while k == WORKERS && now < 14_000
      now += 100
      k = tick(ctl, base, now, 60_000)
    end
    assert_equal 1, k, "a probe that lowered the rate is undone"
    now
  end

  # A crowded machine: the worker waits for a core after every wake-up
  # (runnable 500 permille) though it is busy 5% of the time at 1,000
  # requests a second. More workers would wait the same: none is added.
  # Busy 40% as well, it would be saturated with a core of its own: it is.
  def test_a_light_load_on_a_crowded_machine_adds_no_worker
    base = board
    ctl = Rusp::ElasticControl.new(WORKERS)
    now = 10_000
    while now < 13_000
      now += 100
      assert_equal 1, tick_at(ctl, base, now, 1000, 50, 500), "a light, starved loop stays alone (#{now - 10_000} ms)"
    end
    k = 1
    while k == 1 && now < 15_000
      now += 100
      k = tick_at(ctl, base, now, 30_000, 400, 500)
    end
    assert_equal WORKERS, k, "a starved loop with work for most of the wall clock is joined by every worker"
    done
  end

  def test_a_probe_is_judged_after_the_connections_it_moved_settle
    base = board
    ctl = Rusp::ElasticControl.new(WORKERS)
    now = 10_000
    k = 1
    while k == 1 && now < 12_000
      now += 100
      k = tick(ctl, base, now, 80_000)
    end
    assert_equal WORKERS, k, "a starved, saturated worker is joined by every worker"
    started = now
    # The step moved connections: they wait for their new owners for the
    # first three ticks, then every worker serves more than one did.
    while now < started + 300
      now += 100
      tick(ctl, base, now, 40_000)
    end
    while now < started + 2000
      now += 100
      assert_equal WORKERS, tick(ctl, base, now, 90_000), "the probe is kept (#{now - started} ms after it began)"
    end
    done
  end

  def test_the_dip_an_undone_probe_causes_is_not_a_new_load
    base = board
    ctl = Rusp::ElasticControl.new(WORKERS)
    now = probe_and_undo(ctl, base)
    undone = now
    # Taking the connections back stalls them: the rate dips for two ticks
    # (below two thirds of the failed probe's), then is what it was.
    2.times do
      now += 100
      assert_equal 1, tick(ctl, base, now, 30_000), "no new probe during the dip"
    end
    while now < undone + 2000
      now += 100
      assert_equal 1, tick(ctl, base, now, 80_000), "the back-off holds after the dip (#{now - undone} ms after the undo)"
    end
    done
  end

  def test_a_lasting_different_load_after_an_undo_gets_a_fresh_probe
    base = board
    ctl = Rusp::ElasticControl.new(WORKERS)
    now = probe_and_undo(ctl, base)
    undone = now
    # Half the rate, still saturated, for good (heavier requests): once the
    # change of workers has settled it is a different load, and the
    # back-off it would have waited out is cleared.
    k = 1
    while k == 1 && now < undone + 3000
      now += 100
      k = tick(ctl, base, now, 40_000)
    end
    assert_equal WORKERS, k, "a fresh probe for a different load"
    assert now - undone >= Rusp::ElasticControl::SETTLE_MS, "not before the change of workers settled (#{now - undone} ms)"
    assert now - undone < 5000, "before the back-off would have ended (#{now - undone} ms)"
    done
  end

  # Eight workers, the first four holding WebSockets (250 each, placed at
  # the upgrade) and saturated, all four active. No worker is added: one
  # would take none of the open sockets (a socket never moves) nor the new
  # ones (placed on those four), and sit idle.
  def test_websockets_that_are_all_open_add_no_worker
    n = 8
    base = Rusp::ElasticNative.rusp_el_create(n, 4)
    assert base != 0, "the board is mapped"
    $rusp_el_base = base
    $rusp_el_workers = n
    $rusp_el_pinned = false
    j = 0
    while j < n
      Rusp::ElasticNative.rusp_el_set_accepting(base, j, 1)
      j += 1
    end
    Rusp::ElasticNative.rusp_el_set_want(base, 4)
    ctl = Rusp::ElasticControl.new(n)
    work = [0, 0, 0, 0, 0, 0, 0, 0]
    socks = [250, 250, 250, 250, 0, 0, 0, 0]
    now = 10_000
    while now < 14_000
      now += 100
      ws_tick(base, work, socks, 80_000)
      ctl.tick(now)
      assert_equal 4, Rusp::ElasticNative.rusp_el_active(base), "no worker added for sockets already open (#{now - 10_000} ms)"
      assert_equal 4, Rusp::ElasticNative.rusp_el_want(base), "none forked for them (#{now - 10_000} ms)"
    end
    # New sockets every tick: they are placed on those four workers
    # (EventLoop#ws_target), so still none past them.
    t = now
    while now < t + 2000
      now += 100
      j = 0
      while j < 4
        socks[j] += 20
        j += 1
      end
      ws_tick(base, work, socks, 80_000)
      ctl.tick(now)
      assert_equal 4, Rusp::ElasticNative.rusp_el_want(base), "none past the workers sockets are placed on (#{now - t} ms)"
    end
    # One of them active while sockets arrive: the others are tried.
    Rusp::ElasticNative.rusp_el_set_active(base, 1)
    Rusp::ElasticNative.rusp_el_set_want(base, 1)
    k = 1
    t = now
    while k == 1 && now < t + 3000
      now += 100
      j = 0
      while j < 4
        socks[j] += 20
        j += 1
      end
      ws_tick(base, work, socks, 80_000)
      ctl.tick(now)
      k = Rusp::ElasticNative.rusp_el_want(base)
    end
    assert k > 1, "a probe while sockets arrive (want #{k})"
    assert k <= 4, "within the workers sockets are placed on (want #{k})"
    $rusp_el_base = 0
    $rusp_el_workers = 0
  end

  # The workers holding sockets saturated and starved, the rest idle.
  def ws_tick(base, work, socks, rate)
    busy = 0
    socks.each { |x| busy += 1 if x > 0 }
    j = 0
    while j < socks.size
      on = socks[j] > 0
      work[j] += on ? rate / 10 / busy : 0
      Rusp::ElasticNative.rusp_el_publish(base, j, on ? 1000 : 0, socks[j], 0, work[j])
      Rusp::ElasticNative.rusp_el_set_cpu(base, j, on ? 600 : 0)
      Rusp::ElasticNative.rusp_el_set_run(base, j, on ? 400 : 0)
      j += 1
    end
    nil
  end
end
