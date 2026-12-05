require_relative "test_helper"

# CArray builds an expression -- `CArray.fuse { a + b * c }` -- and asks
# whoever is registered to compute it.  Installing this gem registers one.
#
# The property under test is that installing it changes nothing but the
# speed: every answer here is compared against the one CArray arrives at on
# its own, to the last bit.
class TestExpression < Minitest::Test

  N = 20_000     # above the size at which CArray bothers to ask

  def setup
    unless defined?(CArray::JIT::Expression)
      skip "this CArray does not carry the expression front end " \
           "(needs the plan, the kernel bodies and the build flags)"
    end
    @a = CArray.float64(N) { |i| (i % 97) + 0.5 }
    @b = CArray.float64(N) { |i| (i % 13) + 1.0 }
    @c = CArray.float64(N) { |i| (i % 7) + 2.0 }
    @out = CArray.float64(N)
  end

  def registered
    assert_kind_of CArray::JIT::Expression, CArray.expression_evaluator
  end

  def without_it
    kept, CArray.expression_evaluator = CArray.expression_evaluator, nil
    yield
  ensure
    CArray.expression_evaluator = kept
  end

  # Whether the evaluator computed the expression itself, or handed it back
  # for CArray to walk.  Nothing downstream can tell: a decline is answered
  # by walking the same expression, which arrives at the same values.  So it
  # is asked directly, the way CArray asks it.
  def computed? (view)
    plan = CArray::Fusion.plan(view)
    out = CArray.new(plan.data_type, view.shape)
    out.mask = 0 if plan.masked
    CArray.expression_evaluator.call(plan, out)
  end

  # Computes the expression both ways and compares.  `walked` is the answer
  # CArray reaches by walking; `compiled` is the one this gem reaches.
  #
  # Floats are compared bit for bit -- agreeing to the last one is the
  # property under test, and a tolerance would hide the difference a
  # contraction flag makes.  A masked cell holds whatever the arithmetic
  # left there, which neither side promises anything about, so only the
  # mask itself is compared for those.
  def assert_same_answer (&expression)
    walked = without_it { expression.call.to_ca }
    compiled = expression.call.to_ca
    assert_equal walked.data_type, compiled.data_type
    assert_equal walked.shape, compiled.shape
    mask = walked.has_mask? ? walked.mask.to_a.flatten : Array.new(walked.elements, false)
    if walked.has_mask? || compiled.has_mask?
      assert compiled.has_mask?, "the compiled answer lost the mask"
      assert_equal mask, compiled.mask.to_a.flatten, "masks differ"
    end
    wanted, got = walked.to_a.flatten, compiled.to_a.flatten
    wanted.each_index do |cell|
      next if mask[cell]
      if wanted[cell].is_a?(Float)
        assert_bits_equal wanted[cell], got[cell], "cell #{cell} differs"
      else
        assert_equal wanted[cell], got[cell], "cell #{cell} differs"
      end
    end
  end

  def test_it_is_registered_by_requiring_the_gem
    registered
  end

  # -- the answer ---------------------------------------------------------

  def test_one_operation
    assert_same_answer { CArray.fuse { @a + @b } }
  end

  def test_several
    assert_same_answer { CArray.fuse { (@a + @b) * (@c - @a) + @b * @c - @a } }
  end

  def test_a_function
    assert_same_answer { CArray.fuse { @a.sqrt + @b.log } }
  end

  def test_a_constant_in_the_expression
    assert_same_answer { CArray.fuse { @a * 2.5 + 1.0 } }
  end

  def test_a_constant_that_is_not_an_ordinary_number
    assert_same_answer { CArray.fuse { @a * -0.0 } }
    assert_same_answer { CArray.fuse { @a + Float::NAN } }
    assert_same_answer { CArray.fuse { @a * -Float::INFINITY } }
    assert_same_answer { CArray.fuse { @a * 1e300 * 1e10 } }
    assert_equal true, computed?(CArray.fuse { @a + Float::NAN })
    assert_equal true, computed?(CArray.fuse { @a * -Float::INFINITY })
  end

  # The constants arrive at the call rather than written into the C.  As
  # literals, `x * -1.0` was the compiler's to fold into a negation, which
  # flips the sign of a NaN that CArray's multiply leaves as it is -- and
  # `signbit` shows it.  #assert_same_answer reads every NaN as one, so
  # these compare the bits themselves.
  def assert_same_bits (&expression)
    walked = without_it { expression.call.to_ca }
    compiled = expression.call.to_ca
    format = walked.data_type_name == "float32" ? "e" : "E"
    assert_equal walked.to_a.flatten.map { |v| [v].pack(format) },
                 compiled.to_a.flatten.map { |v| [v].pack(format) }
  end

  def test_a_constant_the_compiler_could_fold_into_something_else
    nans = [Float::NAN, -Float::NAN, 1.5, -0.0]
    [:float64, :float32].each do |type|
      x = CArray.new(type, [N])
      x[] = Array.new(N) { |i| nans[i % nans.size] }
      [-1, -1.0, 1.0, 0.0, -0.0].each do |k|
        assert_same_bits { CArray.fuse { x * k } }
        assert_same_bits { CArray.fuse { x + k } }
      end
      assert_equal true, computed?(CArray.fuse { x * -1.0 })
    end
  end

  def test_a_fill_that_is_a_nan_keeps_its_sign
    g = grid
    assert_same_bits { CArray.fuse { g.shift(2, -3, fill_value: -Float::NAN) + 0.0 } }
    assert_equal true, computed?(CArray.fuse { g.shift(2, -3, fill_value: -Float::NAN) + 0.0 })
  end

  def test_an_array_named_twice
    assert_same_answer { CArray.fuse { @a * @a + @a } }
  end

  def test_integers
    x = CArray.int32(N) { |i| i - N / 2 }
    y = CArray.int32(N) { |i| (i % 5) + 1 }
    assert_same_answer { CArray.fuse { x * y + x } }
    assert_same_answer { CArray.fuse { x / y } }
    assert_same_answer { CArray.fuse { x % y } }
  end

  def test_a_comparison
    assert_same_answer { CArray.fuse { @a > @b } }
  end

  # An Integer power is its own node for a Float array (ipow) and the power
  # kernel for an integer one; both call CArray's op_powi_<type>, which
  # CArray hands over with the bodies.
  def test_integer_powers
    x = CArray.float64(N) { |i| (i - N / 2) * 0.0013 }
    k = CArray.int32(N) { |i| (i % 9) - 4 }
    u = CArray.uint8(N) { |i| i % 5 }
    [2, 3, 0, -2, -7, 2**31, -(2**63)].each do |p|
      assert_same_answer { x.lazy ** p }
      assert_same_answer { x.to_type(:float32).lazy ** p }
    end
    [2, 3, 7].each do |p|
      assert_same_answer { k.lazy ** p }
      assert_same_answer { u.lazy ** p }
    end
    assert_same_answer { (x.lazy * 1.5 + 0.25) ** 3 - x.lazy ** 2 }
    return unless CArray.respond_to?(:__kernel_helpers__)
    assert_equal true, computed?(x.lazy ** 3)
    assert_equal true, computed?(x.lazy ** -2)
    assert_equal true, computed?(k.lazy ** 3)
  end

  # An operand of another type is converted first; the conversion is a node
  # of its own (cast_<type>) with the C cast CArray's walk applies.
  def test_operands_of_different_types
    f = @a.to_type(:float32)
    k = CArray.int32(N) { |i| (i % 9) - 4 }
    t = CArray.boolean(N) { |i| i % 3 == 0 ? 1 : 0 }
    assert_same_answer { f.lazy + @b.lazy }
    assert_same_answer { k.lazy.sin }
    assert_same_answer { k.lazy * f.lazy + @a.lazy }
    assert_same_answer { t.lazy + t.lazy }
    assert_same_answer { f.lazy < @b.lazy }
    return unless CArray.__kernel_body__(:monop, :cast_float64, :int32)
    assert_equal true, computed?(f.lazy + @b.lazy)
    assert_equal true, computed?(k.lazy.sin)
  end

  # A lazy then_else is a select node: masked where its condition is, else
  # where the branch it chooses is.
  def test_a_selection
    k = CArray.int32(N) { |i| (i % 9) - 4 }
    m = @b.copy
    m[CArray.boolean(N) { |i| i % 4 == 0 ? 1 : 0 }] = UNDEF
    c = (@a.lazy > @c.lazy)
    mc = c.copy
    mc[CArray.boolean(N) { |i| i % 5 == 0 ? 1 : 0 }] = UNDEF
    assert_same_answer { (@a.lazy > 3.0).then_else(@a.lazy, 0.0) }
    assert_same_answer { c.then_else(k.lazy, @b.lazy) * 2 }
    assert_same_answer { c.then_else(m.lazy, @a.lazy) + 1 }
    assert_same_answer { mc.lazy.then_else(@a.lazy, m.lazy) }
    assert_same_answer { (@a.lazy > 2).then_else(@a.lazy.sqrt, (@b.lazy < 0).then_else(-@b.lazy, 0.5)) }
    assert_equal true, computed?((@a.lazy > 3.0).then_else(@a.lazy, 0.0))
    assert_equal true, computed?(mc.lazy.then_else(@a.lazy, m.lazy))
  end

  # CArray adds mask rules as it adds operations.  One this gem does not
  # know is a plan it declines, not one it raises on: raising would take
  # the evaluator out of service for every expression after it.
  def test_an_unknown_mask_rule_is_declined
    m = @b.copy
    m[0] = UNDEF
    plan = CArray::Fusion.plan(@a.lazy + m.lazy)
    plan.nodes.last.mask = :a_rule_added_later
    out = CArray.new(plan.data_type, plan.dim)
    out.mask = 0
    assert_equal false, CArray.expression_evaluator.call(plan, out)
  end

  def test_every_comparison
    x = CArray.int32(N) { |i| (i % 11) - 5 }
    y = CArray.int32(N) { |i| (i % 7) - 3 }
    %i[eq ne lt gt le ge].each do |m|
      assert_same_answer { CArray.fuse { @a.send(m, @b) } }
      assert_same_answer { CArray.fuse { x.send(m, y) } }
      assert_same_answer { CArray.fuse { x.send(m, 2) } }
    end
  end

  def test_a_predicate
    z = @a / (@b - 3.0)          # some infinities and a NaN or two
    %i[is_nan is_inf is_finite signbit].each do |m|
      assert_same_answer { CArray.fuse { (z * 1.0).send(m) } }
    end
  end

  def test_a_comparison_inside_an_expression_is_compiled_with_it
    assert_same_answer { CArray.fuse { (@a + @b).gt(@c * 3.0) & @a.lt(50.0) } }
    assert_equal true, computed?(CArray.fuse { (@a + @b).gt(@c * 3.0) })
  end

  def test_a_masked_comparison
    masked = @a.copy
    masked[5] = UNDEF
    assert_same_answer { CArray.fuse { masked.gt(@b) | @c.eq(2.0) } }
  end

  # -- shifted reads ------------------------------------------------------

  ROWS, COLUMNS = 200, 150
  NEIGHBOURS = [[-1, -1], [-1, 0], [-1, 1], [0, -1], [0, 1], [1, -1], [1, 0], [1, 1]].freeze

  def grid (type = :float64)
    CArray.new(type, [ROWS, COLUMNS]) { |i, j| ((i * 7 + j * 3) % 5) }
  end

  def test_a_neighbour_sum
    %i[uint8 int32 float64].each do |type|
      g = grid(type)
      assert_same_answer { CArray.fuse { NEIGHBOURS.map { |di, dj| g.shift(di, dj, fill_value: 0) }.inject(:+) } }
    end
  end

  def test_the_game_of_life_rule
    cells = grid(:uint8).gt(2).uint8
    alive = cells.eq(1)
    assert_same_answer {
      CArray.fuse {
        n = NEIGHBOURS.map { |di, dj| cells.shift(di, dj, fill_value: 0) }.inject(:+)
        n.eq(3) | (alive & n.eq(2))
      }
    }
  end

  def test_a_shift_is_compiled_rather_than_handed_back
    g = grid
    assert_equal true, computed?(CArray.fuse { g.shift(1, 0, fill_value: 0) - g })
  end

  def test_a_fill_value
    g = grid
    assert_same_answer { CArray.fuse { g.shift(2, -3, fill_value: 9.5) + g } }
  end

  def test_a_fill_that_masks
    g = grid
    assert_same_answer { CArray.fuse { g.shift(1, 1, fill_value: UNDEF) * 2.0 } }
  end

  def test_a_boolean_fill
    g = CArray.boolean(100, 200) { |i, j| (i + j) % 3 == 0 }
    [0, 1, false, true].each do |fill|
      assert_same_answer { CArray.fuse { g.shift(1, -1, fill_value: fill).eq(g) } }
    end
  end

  def test_a_shift_of_a_masked_array
    g = grid
    g[3, 4] = UNDEF
    g[0, 0] = UNDEF
    assert_same_answer { CArray.fuse { g.shift(-1, 1, fill_value: 0) + g } }
  end

  def test_a_shift_further_than_the_array
    g = grid
    assert_same_answer { CArray.fuse { g.shift(ROWS + 5, 0, fill_value: 1.0) + g } }
    assert_same_answer { CArray.fuse { g.shift(0, -COLUMNS - 5, fill_value: 1.0) + g } }
  end

  def test_one_and_three_axes
    line = CArray.float64(N) { |i| (i % 9) * 1.0 }
    assert_same_answer { CArray.fuse { line.shift(1, fill_value: 0) - line.shift(-1, fill_value: 0) } }
    cube = CArray.float64(40, 30, 20) { |i, j, k| (i + 2 * j + 3 * k) % 11 }
    assert_same_answer {
      CArray.fuse { cube.shift(1, 0, 0) + cube.shift(0, -1, 0) + cube.shift(0, 0, 1) - cube * 3.0 }
    }
  end

  def test_a_shifted_read_of_the_array_it_writes_into
    # It would read cells it has already written, so it is handed back.
    walked = grid
    without_it { walked[] = CArray.fuse { walked.shift(1, 0, fill_value: 0) + walked } }
    compiled = grid
    compiled[] = CArray.fuse { compiled.shift(1, 0, fill_value: 0) + compiled }
    assert_arrays_bits_equal walked, compiled
  end

  # -- views --------------------------------------------------------------
  #
  # An operand that is not laid out end to end is read where it lies, by its
  # strides, rather than handed back.

  def test_a_column_of_a_wider_array
    wide = CArray.float64(N, 3) { |i, j| i + j * 0.5 }
    column = wide[nil, 1]
    assert_equal true, computed?(CArray.fuse { column * 2.0 })
    assert_same_answer { CArray.fuse { column * 2.0 } }
  end

  def test_a_slice_and_a_stepped_slice
    wide = CArray.float64(ROWS, 2 * COLUMNS) { |i, j| 0.001 * (i + j) + 0.5 }
    g = grid
    plain = wide[nil, 0...COLUMNS]
    stepped = wide[nil, (0...2 * COLUMNS).step(2)]
    assert_equal true, computed?(CArray.fuse { stepped.sin })
    assert_same_answer { CArray.fuse { stepped.sin } }
    assert_same_answer { CArray.fuse { plain * g + stepped } }
  end

  def test_a_broadcast_operand
    column = CArray.float64(ROWS, 1) { |i, _| 0.01 * i + 0.3 }
    row = CArray.float64(1, COLUMNS) { |_, j| 0.02 * j - 0.1 }
    g = grid
    assert_equal true, computed?(column.lazy * g.lazy)
    assert_same_answer { column.lazy * g.lazy }
    assert_same_answer { column.lazy * row.lazy + g.lazy }
  end

  def test_a_masked_broadcast_operand
    column = CArray.float64(ROWS, 1) { |i, _| 0.01 * i + 0.3 }
    column[3, 0] = UNDEF
    g = grid
    g[5, 7] = UNDEF
    assert_same_answer { column.lazy * g.lazy }
  end

  def test_a_transpose_and_a_reversal
    g = grid
    across = CArray.float64(COLUMNS, ROWS) { |i, j| (i * 5 + j) % 17 }
    assert_same_answer { CArray.fuse { across.transpose + g } }
    assert_same_answer { CArray.fuse { g.flip * 2.0 - g } }
  end

  def test_a_gathered_operand
    # No strides of its own: CArray lends a packed copy of it.
    g = grid
    picked = CArray.float64(2 * ROWS, COLUMNS) { |i, j| (i + 2 * j) % 13 }[CArray.int64(ROWS).seq! * 2, nil]
    assert_equal true, computed?(CArray.fuse { picked + g })
    assert_same_answer { CArray.fuse { picked + g } }
  end

  def test_a_shift_of_a_slice
    wide = CArray.float64(ROWS, 2 * COLUMNS) { |i, j| (i * 3 + j) % 7 }
    wide[4, 4] = UNDEF
    slice = wide[nil, (0...2 * COLUMNS).step(2)]
    assert_same_answer { CArray.fuse { slice.shift(1, -1, fill_value: 0.0) + slice } }
  end

  def test_a_store_into_a_view
    g = grid
    walked = CArray.float64(ROWS, 2 * COLUMNS) { |i, j| i - j * 0.5 }
    without_it { walked[nil, (0...2 * COLUMNS).step(2)] = CArray.fuse { g * 3.0 + 1.0 } }
    compiled = CArray.float64(ROWS, 2 * COLUMNS) { |i, j| i - j * 0.5 }
    compiled[nil, (0...2 * COLUMNS).step(2)] = CArray.fuse { g * 3.0 + 1.0 }
    assert_arrays_bits_equal walked, compiled
    across = CArray.float64(COLUMNS, ROWS)
    across.transpose[] = CArray.fuse { g.sin }
    assert_arrays_bits_equal without_it { CArray.fuse { g.sin }.to_ca }, across.transpose.to_ca
  end

  # -- storing ------------------------------------------------------------

  def test_a_store_fills_the_array_it_was_given
    want = without_it { (CArray.fuse { @a + @b * @c }).to_ca }
    @out[] = CArray.fuse { @a + @b * @c }
    assert_arrays_bits_equal want, @out
  end

  def test_an_expression_over_the_array_it_writes_into
    walked = @a.copy
    without_it { walked[] = CArray.fuse { walked * 2.0 + 1.0 } }
    compiled = @a.copy
    compiled[] = CArray.fuse { compiled * 2.0 + 1.0 }
    assert_arrays_bits_equal walked, compiled
  end

  # -- masks --------------------------------------------------------------

  def test_a_mask_travels_the_same_way
    masked = @a.copy
    masked[3] = UNDEF
    masked[N - 1] = UNDEF
    assert_same_answer { CArray.fuse { masked + @b * @c } }
  end

  def test_boolean_and_or_stay_three_valued
    p1 = CArray.boolean(N) { |i| i.even? }
    p2 = CArray.boolean(N) { |i| i % 3 == 0 }
    p1[1] = UNDEF
    p2[2] = UNDEF
    assert_same_answer { CArray.fuse { p1 | p2 } }
    assert_same_answer { CArray.fuse { p1 & p2 } }
    assert_same_answer { CArray.fuse { p1 ^ p2 } }
  end

  def test_a_masked_zero_divisor_is_not_divided_by
    x = CArray.int32(N) { |i| i + 1 }
    z = CArray.int32(N) { |i| i % 3 }
    z[:eq, 0] = UNDEF
    assert_same_answer { CArray.fuse { x / z } }
    assert_same_answer { CArray.fuse { x % z } }
  end

  # A masked zero has to be stepped over by the kernel, not by the fallback:
  # declining would reach the same answer by walking, so the test above
  # cannot tell which one produced it.  This asks the evaluator.
  def test_the_kernel_is_what_steps_over_a_masked_zero_divisor
    x = CArray.int32(N) { |i| i + 1 }
    z = CArray.int32(N) { |i| i % 3 }
    z[:eq, 0] = UNDEF
    assert_equal true, computed?(CArray.fuse { x / z })
  end

  def test_an_unmasked_zero_divisor_still_raises
    x = CArray.int32(N) { |i| i + 1 }
    z = CArray.int32(N) { |i| i % 3 }
    assert_raises(ZeroDivisionError) { (CArray.fuse { x / z }).to_ca }
    # And the evaluator is still there afterwards.  CArray retires an
    # evaluator that raises, for the rest of the process and with a warning,
    # so a zero divisor reported out of the kernel would turn one expression
    # into every later one being walked.
    registered
  end

  # The kernel declines rather than reporting it, which is what keeps the
  # evaluator registered above.
  def test_an_unmasked_zero_divisor_is_handed_back
    x = CArray.int32(N) { |i| i + 1 }
    z = CArray.int32(N) { |i| i % 3 }
    assert_equal false, computed?(CArray.fuse { x / z })
  end

  # -- declining ----------------------------------------------------------

  def test_a_destination_that_writes_one_cell_twice_is_left_to_CArray
    # Every row of the view is one cell of `row`, so which value it keeps
    # is the order the cells are written in, and that is the walk's.
    g = grid
    walked = CArray.float64(ROWS) { |i| i * 1.0 }
    without_it {
      walked.as_strided(shape: [ROWS, COLUMNS], strides: [8, 0])[] = CArray.fuse { g * 2.0 }
    }
    row = CArray.float64(ROWS) { |i| i * 1.0 }
    target = row.as_strided(shape: [ROWS, COLUMNS], strides: [8, 0])
    plan = CArray::Fusion.plan(CArray.fuse { g * 2.0 })
    assert_equal false, CArray.expression_evaluator.call(plan, target)
    target[] = CArray.fuse { g * 2.0 }
    assert_arrays_bits_equal walked, row
  end

  def test_an_object_array_is_left_to_CArray
    # Its kernels call back into the interpreter, so CArray does not even
    # describe one in a plan.  Compared by what is handed over rather than
    # by the answer, because materialising an object expression this size
    # is broken in CArray itself (see the note in test_helper.rb).
    objects = CArray.object(N) { |i| Rational(i, 3) }
    assert_nil CArray::Fusion.plan(CArray.fuse { objects + 1 })
  end

  def test_a_small_expression_is_never_asked_about
    small = CArray.float64(4) { |i| i.to_f }
    assert_same_answer { CArray.fuse { small + small } }
  end

  # -- the flags ----------------------------------------------------------

  def test_it_builds_the_way_CArray_did
    # The answer is compared against the eager kernel, so it has to be built
    # the way the eager kernel was.  The Prism front end answers to a Ruby
    # loop instead, and wants the opposite on contraction.
    #
    # -march=native is the one flag that can be left out: CARRAY_MARCH_NATIVE=0
    # takes it out of everything this gem compiles.
    flags = CArray::BUILD_FLAGS.split
    flags -= ["-march=native"] if CArray::JIT::Compiler::MARCH_NATIVE.empty?
    flags.each do |flag|
      assert_includes CArray::JIT::Expression::FLAGS, flag
    end
    assert_equal CArray::JIT::Compiler::FLAGS.include?("-march=native"),
                 CArray::JIT::Expression::FLAGS.include?("-march=native")
    refute_includes CArray::JIT::Expression::FLAGS, "-ffp-contract=off"
    assert_includes CArray::JIT::Compiler::FLAGS, "-ffp-contract=off"
  end

  def test_the_two_front_ends_do_not_share_a_cached_object
    one = CArray::JIT::Compiler.digest("int f(void) { return 1; }")
    two = CArray::JIT::Compiler.digest("int f(void) { return 1; }",
                                       CArray::JIT::Expression::FLAGS)
    refute_equal one, two
  end
end
