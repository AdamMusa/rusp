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
    k = Rusp::ElasticNative.rusp_el_active(base)
    j = 0
    while j < WORKERS
      on = j < k
      @work[j] += on ? rate / 10 / k : 0
      Rusp::ElasticNative.rusp_el_publish(base, j, on ? 1000 : 0, 0, 0, @work[j])
      Rusp::ElasticNative.rusp_el_set_cpu(base, j, on ? 600 : 0)
      Rusp::ElasticNative.rusp_el_set_run(base, j, on ? 400 : 0)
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
end
