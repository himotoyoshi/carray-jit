require_relative "test_helper"

# An inner loop's range may be written over another index: `(p+1...3)`, which
# is the shape a triangular loop takes.
#
# The C for it was always emitted -- `for (int64_t k = p + 1; k < 3; k++)` --
# and what stood in the way was the call, where each index's range is worked
# out as a pair of numbers so that a subscript can be held to its array.  A
# range over another index has no single pair to be, so it is read as an
# interval instead, at its widest.
#
# Widest is the safe direction: it covers every pass the loop can take, so a
# subscript this says is inside really is.  What it costs is that a reach
# nothing actually makes can still be refused, and the message says so.
class TestIndexDependentRanges < Minitest::Test

  # ---------- the shape it was wanted for ----------

  # Example 4 of PROPOSAL_LOCAL_ARRAYS: a 3x3 solve per cell.  The proposal
  # had to write both triangular loops as `if`, and this is the pair.
  def solve (coefficients, triangular)
    ny, nx = coefficients.shape[0, 2]
    x = CArray.float64(ny, nx, 3)
    if triangular
      CArray.jit_for(ny, nx) { |i, j|
        m = CArray.float64(3, 4)
        3.times { |r| 4.times { |c| m[r, c] = coefficients[i, j, r, c] } }
        3.times { |p|
          (p + 1...3).each { |r|
            f = m[r, p] / m[p, p]
            4.times { |c| m[r, c] -= f * m[p, c] }
          }
        }
        sol = CArray.float64(3)
        2.step(0, -1) { |r|
          s = m[r, 3]
          (r + 1...3).each { |c| s -= m[r, c] * sol[c] }
          sol[r] = s / m[r, r]
        }
        3.times { |r| x[i, j, r] = sol[r] }
      }
    else
      CArray.jit_for(ny, nx) { |i, j|
        m = CArray.float64(3, 4)
        3.times { |r| 4.times { |c| m[r, c] = coefficients[i, j, r, c] } }
        3.times { |p|
          3.times { |r|
            if r > p
              f = m[r, p] / m[p, p]
              4.times { |c| m[r, c] -= f * m[p, c] }
            end
          }
        }
        sol = CArray.float64(3)
        2.step(0, -1) { |r|
          s = m[r, 3]
          3.times { |c| s -= m[r, c] * sol[c] if c > r }
          sol[r] = s / m[r, r]
        }
        3.times { |r| x[i, j, r] = sol[r] }
      }
    end
    x
  end

  def dominant_coefficients (ny, nx)
    coefficients = CArray.float64(ny, nx, 3, 4)
    coefficients.seq!(1.0, 0.25)
    ny.times { |i| nx.times { |j| 3.times { |r|
      coefficients[i, j, r, r] = coefficients[i, j, r, r] + 20.0
    } } }
    coefficients
  end

  def test_the_triangular_solve_matches_the_one_written_with_if
    coefficients = dominant_coefficients(3, 4)
    assert_arrays_bits_equal(solve(coefficients, false).flatten,
                             solve(coefficients, true).flatten)
  end

  # Example 5: Neville, whose inner range is `(0...4-m)`.
  def test_neville_with_a_dependent_range_matches_the_if_version
    triangular = CArray.jit_function(
      "double nv_tri(double x, const double xs[4], const double ys[4])") { |x, xs, ys|
      t = CArray.float64(4)
      4.times { |k| t[k] = ys[k] }
      (1...4).each { |m|
        (0...4 - m).each { |k|
          t[k] = ((x - xs[k + m]) * t[k] + (xs[k] - x) * t[k + 1]) /
                 (xs[k] - xs[k + m])
        }
      }
      t[0]
    }
    guarded = CArray.jit_function(
      "double nv_if(double x, const double xs[4], const double ys[4])") { |x, xs, ys|
      t = CArray.float64(4)
      4.times { |k| t[k] = ys[k] }
      (1...4).each { |m|
        (0...3).each { |k|
          if k < 4 - m
            t[k] = ((x - xs[k + m]) * t[k] + (xs[k] - x) * t[k + 1]) /
                   (xs[k] - xs[k + m])
          end
        }
      }
      t[0]
    }
    xs = CArray.float64(4)
    ys = CArray.float64(4)
    [0.0, 1.0, 2.0, 3.0].each_with_index { |v, k| xs[k] = v }
    [1.0, 2.5, 0.5, 4.0].each_with_index { |v, k| ys[k] = v }
    [0.5, 1.5, 2.25, 2.75].each do |query|
      assert_bits_equal(guarded.call(query, xs, ys),
                        triangular.call(query, xs, ys), "at x = #{query}")
    end
  end

  # ---------- a captured array under a triangular loop ----------

  def test_a_captured_array_read_through_a_dependent_range
    a = CArray.float64(3, 3).seq!(1.0)
    out = CArray.float64(3)
    CArray.jit_for(3) { |i|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + a[i, k] } }
      out[i] = s
    }
    reference = (0...3).map { |i|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + a[i, k] } }
      s
    }
    assert_arrays_bits_equal(CArray.float64(3) { reference }, out)
  end

  def test_a_dependent_range_that_really_does_leave_the_array_is_refused
    a = CArray.float64(3, 3).seq!(1.0)
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(3) { |i|
        s = 0.0
        3.times { |p| (p + 1...4).each { |k| s = s + a[i, k] } }
        out[i] = s
      }
    end
    assert_match(/cannot end at 4/, error.message)
  end

  # A step lands on the cells its pass started on, and the start moves with
  # `p`: 0, 3, 6 on one pass and 1, 4, 7 on the next.  Stepped out from the
  # earliest start alone the reach stopped at 6, and the kernel wrote
  # `dst[1, 7]` into the row after it.
  def test_a_stepped_range_whose_start_moves_is_held_to_every_pass
    dst = CArray.float64(3, 7)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(1) { |i|
        2.times { |p| (p...8).step(3) { |k| dst[p, k] = 99.0 } }
      }
    end
    assert_match(/cannot end at 8/, error.message)
    assert_equal([0.0] * 21, dst.to_a.flatten)
  end

  # The same counting down: 7, 4, 1 from one start and 6, 3, 0 from the
  # next, so `k - 1` reaches -1 though the earliest start never does.
  def test_a_stepped_range_counting_down_whose_start_moves
    dst = CArray.float64(8)
    assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(1) { |i|
        2.times { |p| (7 - p).step(0, -3) { |k| dst[k - 1] = 5.0 } }
      }
    end
    assert_equal([0.0] * 8, dst.to_a)
  end

  # And where every pass does fit, the loop runs as Ruby would run it.
  def test_a_stepped_range_whose_start_moves_inside_the_array
    dst = CArray.float64(3, 8)
    CArray.jit_for(1) { |i|
      3.times { |p| (p...8).step(3) { |k| dst[p, k] = k + 10.0 * p } }
    }
    reference = CArray.float64(3, 8)
    3.times { |p| (p...8).step(3) { |k| reference[p, k] = k + 10.0 * p } }
    assert_equal(reference.to_a, dst.to_a)
  end

  # ---------- the shapes a range may take ----------

  def test_a_range_built_with_a_product
    out = CArray.float64(2)
    CArray.jit_for(2) { |i|
      s = 0.0
      3.times { |p| (p * 2...8).each { |k| s = s + k } }
      out[i] = s
    }
    reference = (0...3).inject(0.0) { |total, p|
      total + (p * 2...8).inject(0.0) { |t, k| t + k }
    }
    assert_equal([reference] * 2, out.to_a)
  end

  def test_a_triangular_loop_that_counts_down
    out = CArray.float64(2)
    CArray.jit_for(2) { |i|
      s = 0.0
      3.times { |p| p.step(0, -1) { |k| s = s + k } }
      out[i] = s
    }
    reference = (0...3).inject(0.0) { |total, p|
      total + p.step(0, -1).inject(0.0) { |t, k| t + k }
    }
    assert_equal([reference] * 2, out.to_a)
  end

  def test_a_range_over_the_kernels_own_index
    a = CArray.float64(4).seq!(1.0)
    out = CArray.float64(4)
    CArray.jit_for(4) { |i|
      s = 0.0
      (i...4).each { |k| s = s + a[k] }
      out[i] = s
    }
    reference = (0...4).map { |i| (i...4).inject(0.0) { |t, k| t + a[k] } }
    assert_arrays_bits_equal(CArray.float64(4) { reference }, out)
  end

  def test_a_range_nested_two_deep
    out = CArray.float64(2)
    CArray.jit_for(2) { |i|
      s = 0.0
      4.times { |p| (p...4).each { |q| (q...4).each { |r| s = s + r } } }
      out[i] = s
    }
    reference = 0.0
    4.times { |p| (p...4).each { |q| (q...4).each { |r| reference += r } } }
    assert_equal([reference] * 2, out.to_a)
  end

  # ---------- what the widest reading costs ----------

  # `(p-1)*(p-1)` is never negative, but the interval of `p-1` straddles zero,
  # so its square is read as reaching -1.  The loop never starts there; the
  # widest reading does, and the message has to say why.
  def test_a_reach_the_loop_never_makes_is_refused_and_says_why
    a = CArray.float64(3, 3).seq!(1.0)
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(3) { |i|
        s = 0.0
        3.times { |p| ((p - 1) * (p - 1)...3).each { |k| s = s + a[i, k] } }
        out[i] = s
      }
    end
    assert_match(/cannot start at -1/, error.message)
    assert_match(/is written over `p`/, error.message)
    assert_match(/read here at its widest/, error.message)
    assert_match(/further than it goes on any one pass/, error.message)
  end

  # A range that mentions no index says nothing about widest readings.
  def test_an_ordinary_range_keeps_its_own_message
    a = CArray.float64(3).seq!(1.0)
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(3) { |i|
        s = 0.0
        (0...4).each { |k| s = s + a[k] }
        out[i] = s
      }
    end
    assert_match(/cannot end at 4/, error.message)
    refute_match(/widest/, error.message)
  end

  # ---------- a local array under a dependent range ----------

  # The compile-time check only covers axes whose range is literal
  # throughout, so an axis indexed by a dependent range is checked at the
  # access instead.
  def test_a_local_array_out_of_range_under_a_dependent_range_raises
    out = CArray.float64(2)
    assert_raises(IndexError) do
      CArray.jit_for(2) { |i|
        w = CArray.float64(3)
        3.times { |p| (p...6).each { |k| w[k] = 1.0 } }
        out[i] = w[0]
      }
    end
  end

  def test_a_local_array_inside_its_shape_is_taken
    out = CArray.float64(2)
    CArray.jit_for(2) { |i|
      w = CArray.float64(4)
      (0...4).each { |k| w[k] = 0.0 }
      3.times { |p| (p...3).each { |k| w[k] = w[k] + 1.0 } }
      out[i] = w[0] + w[1] + w[2]
    }
    # w[0] is written once (p = 0), w[1] twice, w[2] three times.
    assert_equal([6.0, 6.0], out.to_a)
  end

  # ---------- every entry point ----------

  def test_a_dependent_range_in_every_entry_point
    a = CArray.float64(4).seq!(1.0)

    out = CArray.float64(4)
    CArray.jit_for(4) { |i|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + k } }
      out[i] = s
    }
    assert_equal([5.0] * 4, out.to_a, "jit_for")

    each = CArray.float64(4)
    CArray.jit_each {
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + a * k } }
      each = s
    }
    assert_equal((0...4).map { |k| a[k] * 5.0 }, each.to_a, "jit_each")

    mapped = CArray.jit_map {
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + a * k } }
      s
    }
    assert_equal((0...4).map { |k| a[k] * 5.0 }, mapped.to_a, "jit_map")

    image = CArray.float64(6, 6).seq!
    stencilled = CArray.jit_stencil(image, border: :clamp) { |win|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + win[0, 0] * k } }
      s
    }
    assert_equal(image[2, 2] * 5.0, stencilled[2, 2], "jit_stencil")

    body = CArray.jit_function("double tri(double x)") { |x|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + x * k } }
      s
    }
    assert_equal(10.0, body.call(2.0), "a function body")
  end

  # A stencil works its frame out from the same ranges, so the border has to
  # come out right too.
  def test_a_stencil_border_under_a_dependent_range
    image = CArray.float64(6, 6).seq!
    dependent = CArray.jit_stencil(image, border: :clamp) { |win|
      s = 0.0
      3.times { |p| (p + 1...3).each { |k| s = s + win[-1, 0] * k } }
      s
    }
    guarded = CArray.jit_stencil(image, border: :clamp) { |win|
      s = 0.0
      3.times { |p| (0...3).each { |k| s = s + win[-1, 0] * k if k > p } }
      s
    }
    assert_equal(guarded.to_a, dependent.to_a,
                 "the frame is the same either way it is written")
  end

  # ---------- what a range still may not be ----------

  # ---------- a range the data decides ----------

  # A range read from a local or a cell is known only when its loop is
  # reached.  The loop runs it; a subscript it walks is checked at each
  # access, as a computed position is.
  def test_a_range_over_a_local_variable_runs
    out = CArray.float64(2)
    CArray.jit_for(2) { |i|
      s = 0.0
      n = 2
      (n...3).each { |k| s = s + k }
      out[i] = s
    }
    assert_equal [2.0, 2.0], out.to_a
  end

  def test_a_range_read_from_a_cell_bounds_a_walked_subscript
    bound = CA_INT32([2, 3])
    m = CA_INT32([[1, 2, 3], [4, 5, 6]])
    out = CArray.int32(2)
    CArray.jit_for(2) { |i|
      s = 0
      (0...bound[i]).each { |j| s = s + m[i, j] }
      out[i] = s
    }
    assert_equal [3, 15], out.to_a
  end

  def test_a_subscript_past_a_range_read_from_a_cell_raises_index_error
    bound = CA_INT32([2, 4])
    m = CA_INT32([[1, 2, 3], [4, 5, 6]])
    out = CArray.int32(2)
    assert_raises(IndexError) do
      CArray.jit_for(2) { |i|
        s = 0
        (0...bound[i]).each { |j| s = s + m[i, j] }
        out[i] = s
      }
    end
  end

  def test_a_range_read_from_a_cell_writes_through_its_index
    bound = CA_INT32([1, 3])
    w = CArray.int32(2, 4)
    CArray.jit_for(2) { |i|
      (0...bound[i]).each { |j| w[i, j + 1] = j + 1 }
    }
    assert_equal [[0, 1, 0, 0], [0, 1, 2, 3]], w.to_a
  end

  def test_a_range_over_an_index_whose_range_the_data_decides
    bound = CA_INT32([1, 2])
    m = CA_INT32([[1, 2], [3, 4]])
    out = CArray.int32(2)
    CArray.jit_for(2) { |i|
      s = 0
      (0...bound[i]).each { |k| (0..k).each { |j| s = s + m[i, j] } }
      out[i] = s
    }
    assert_equal [1, 10], out.to_a
  end

  def test_a_range_over_a_sibling_loops_index_is_refused
    refuse(<<~RUBY, /no value supplied for `p`/, arrays: { :out => "float64" })
      proc { |i|
        s = 0.0
        3.times { |p| s = s + p }
        (p + 1...3).each { |k| s = s + k }
        out[i] = s
      }
    RUBY
  end

  def test_a_range_over_a_deeper_index_is_refused
    refuse(<<~RUBY, /no value supplied for `q`/, arrays: { :out => "float64" })
      proc { |i|
        s = 0.0
        (q + 1...3).each { |p| 3.times { |q| s = s + q } }
        out[i] = s
      }
    RUBY
  end

  # ---------- an ordinary range is untouched ----------

  def test_a_range_of_literals_gives_the_same_span_it_always_did
    a = CArray.float64(5).seq!(1.0)
    out = CArray.float64(3)
    CArray.jit_for(3) { |i|
      s = 0.0
      (1...4).each { |k| s = s + a[k] }
      out[i] = s
    }
    total = (1...4).inject(0.0) { |t, k| t + a[k] }
    assert_equal([total] * 3, out.to_a)
  end

  def test_a_range_over_a_captured_integer_still_works
    a = CArray.float64(5).seq!(1.0)
    out = CArray.float64(3)
    limit = 4
    CArray.jit_for(3) { |i|
      s = 0.0
      (1...limit).each { |k| s = s + a[k] }
      out[i] = s
    }
    total = (1...limit).inject(0.0) { |t, k| t + a[k] }
    assert_equal([total] * 3, out.to_a)
  end

end
