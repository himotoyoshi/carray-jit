require_relative "test_helper"

# The contraction convention: an index repeated in the term is summed.
#
#   CArray.jit_contract { |i, j, k| c[i,j] = a[i,k] * b[k,j] }
#
# The repetition is the notation -- it is what stands in for the sigma -- so
# the assignment does not decide what is summed and cannot make an index
# disappear.  The left-hand side says where the result goes and in what order
# its axes lie, and must name exactly the free indices.
#
# No extent is given, because each index's extent is fixed by the axes it
# addresses; an index whose axes disagree is the shape error a contraction
# exists to catch.
class TestContract < Minitest::Test

  # With nothing to assign into, the result is allocated and returned, its
  # axes being the free indices in the order the block named them.
  def test_the_returned_form
    ni, nk, nj = 3, 4, 2
    a = CArray.float64(ni, nk).seq!(1)
    b = CArray.float64(nk, nj).seq!(1)
    c = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }

    assert_instance_of(CArray, c)
    assert_equal([ni, nj], c.shape)
    assert_equal("float64", c.data_type_name)
    expected = (0...ni).map { |i|
      (0...nj).map { |j| (0...nk).sum { |k| a[i,k] * b[k,j] } } }
    assert_equal(expected, c.to_a)
  end

  # The parameter order is where the result's axis order is stated.
  def test_the_parameter_order_gives_the_axis_order
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(4, 2).seq!(1)
    straight = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }
    swapped = CArray.jit_contract { |j, i, k| a[i,k] * b[k,j] }
    assert_equal([3, 2], straight.shape)
    assert_equal([2, 3], swapped.shape)
    assert_equal(straight.transpose.to_a, swapped.to_a)
  end

  # Every index summed leaves no free axis, so the result is a number in a
  # one-cell array.
  def test_the_returned_form_with_nothing_free
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(3, 4).seq!(2)
    result = CArray.jit_contract { |i, k| a[i,k] * b[i,k] }
    assert_equal([1], result.shape)
    assert_equal((0...3).sum { |i| (0...4).sum { |k| a[i,k] * b[i,k] } }, result[0])
  end

  def test_the_returned_form_keeps_integers_integral
    a = CArray.int64(2, 3).seq!(1)
    b = CArray.int64(3, 2).seq!(1)
    c = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }
    assert_equal("int64", c.data_type_name)
    assert_equal([[22, 28], [49, 64]], c.to_a)
  end

  # The type a contraction is collected into is the type its summand computes
  # in, which is the same question `jit_map` answers -- and it is answered by
  # the same table now.  It was not: a second copy at the allocation site knew
  # float64, cmplx128 and nothing else, so these three came back int64.
  def test_the_returned_form_takes_the_type_the_summand_computes_in
    singles = CArray.float32(2, 2).seq!(1.5)
    product = CArray.jit_contract { |i, j, k| singles[i,k] * singles[k,j] }
    assert_equal("float32", product.data_type_name)
    expected = (0...2).map { |i|
      (0...2).map { |j| (0...2).sum { |k| singles[i,k] * singles[k,j] } } }
    assert_equal(expected, product.to_a)

    large = CArray.uint64(2) { |i| i.zero? ? 2**63 : 5 }
    unit = CArray.uint64(2).seq!(1, 0)
    total = CArray.jit_contract { |k| large[k] * unit[k] }
    assert_equal("uint64", total.data_type_name)
    assert_equal(2**63 + 5, total[0], "the value wrapped")

    complexes = CArray.cmplx64(2, 2) { |i, j| Complex(i + 1, j) }
    squared = CArray.jit_contract { |i, j, k| complexes[i,k] * complexes[k,j] }
    assert_equal("cmplx64", squared.data_type_name)
  end

  def test_the_returned_and_assigned_forms_agree
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(4, 2).seq!(1)
    returned = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }
    box = CArray.float64(3, 2)
    CArray.jit_contract { |i, j, k| box[i,j] = a[i,k] * b[k,j] }
    assert_equal(returned.to_a, box.to_a)
  end

  def test_matrix_multiply
    ni, nk, nj = 3, 4, 2
    a = CArray.float64(ni, nk).seq!(1)
    b = CArray.float64(nk, nj).seq!(1)
    c = CArray.float64(ni, nj)
    CArray.jit_contract { |i, j, k| c[i,j] = a[i,k] * b[k,j] }
    expected = (0...ni).map { |i|
      (0...nj).map { |j| (0...nk).sum { |k| a[i,k] * b[k,j] } } }
    assert_equal(expected, c.to_a)
  end

  def test_matrix_times_vector
    ni, nk = 3, 4
    a = CArray.float64(ni, nk).seq!(1)
    v = CArray.float64(nk).seq!(1)
    result = CArray.float64(ni)
    CArray.jit_contract { |i, k| result[i] = a[i,k] * v[k] }
    assert_equal((0...ni).map { |i| (0...nk).sum { |k| a[i,k] * v[k] } },
                 result.to_a)
  end

  # Every index summed over, into a one-cell box.
  def test_a_full_contraction
    ni, nk = 3, 4
    a = CArray.float64(ni, nk).seq!(1)
    b = CArray.float64(ni, nk).seq!(2)
    box = CArray.float64(1)
    CArray.jit_contract { |i, k| box[0] = a[i,k] * b[i,k] }
    assert_equal((0...ni).sum { |i| (0...nk).sum { |k| a[i,k] * b[i,k] } }, box[0])
  end

  # One index on two axes of one array.
  def test_a_trace
    size = 4
    square = CArray.float64(size, size).seq!(1)
    box = CArray.float64(1)
    CArray.jit_contract { |i| box[0] = square[i,i] }
    assert_equal((0...size).sum { |i| square[i,i] }, box[0])
  end

  # `total[i] = a[i,k]` has nothing standing in for a sigma -- `k` appears
  # once -- so summing over it would be the assignment quietly meaning
  # something it does not say.  That is not the convention, and it is not
  # accepted.
  def test_a_sum_along_an_axis_is_not_a_contraction
    ni, nk = 3, 4
    a = CArray.float64(ni, nk).seq!(1)
    total = CArray.float64(ni)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k| total[i] = a[i,k] }
    end
    assert_match(/`k` appears once, so it is free and must be on the left/,
                 error.message)
    assert_match(/jit_for/, error.message)
  end

  def test_an_index_summed_over_cannot_also_be_free
    ni, nk = 3, 4
    a = CArray.float64(ni, nk).seq!(1)
    b = CArray.float64(ni, nk).seq!(2)
    out = CArray.float64(ni)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k| out[i] = a[i,k] * b[i,k] }
    end
    assert_match(/`i` is repeated on the right, so it is summed over/,
                 error.message)
  end

  def test_an_index_that_names_no_axis
    a = CArray.float64(3, 4).seq!(1)
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k, z| out[i] = a[i,k] * a[i,k] }
    end
    assert_match(/`z` names no axis here/, error.message)
  end

  # Three positions are not a pair to choose between: they are one index read
  # at three of them, and the sum runs along the cube's long diagonal.
  def test_an_index_appearing_more_than_twice
    size = 3
    cube = CArray.float64(size, size, size).seq!(1)
    out = CArray.float64(1)
    CArray.jit_contract { |i| out[0] = cube[i,i,i] }
    assert_equal((0...size).sum { |i| cube[i,i,i] }, out[0])
  end

  # The same index summed while another stays free, read at three positions
  # across two arrays.
  def test_an_index_repeated_across_arrays
    a = CArray.float64(3, 3).seq!(1)
    result = CArray.jit_contract { |i, k| a[i,k] * a[k,k] }
    expected = (0...3).map { |i| (0...3).sum { |k| a[i,k] * a[k,k] } }
    assert_equal([3], result.shape)
    assert_equal(expected, result.to_a)
  end

  def test_a_double_contraction
    ni, nk, nl, nj = 3, 4, 3, 2
    left = CArray.float64(ni, nk, nl).seq!(1)
    right = CArray.float64(nl, nk, nj).seq!(1)
    result = CArray.float64(ni, nj)
    CArray.jit_contract { |i, j, k, l| result[i,j] = left[i,k,l] * right[l,k,j] }
    expected = (0...ni).map { |i|
      (0...nj).map { |j|
        (0...nk).sum { |k| (0...nl).sum { |l| left[i,k,l] * right[l,k,j] } } } }
    assert_equal(expected, result.to_a)
  end

  # Nothing is summed over here; the convention covers that too.
  def test_an_outer_product
    ni, nj = 3, 2
    left = CArray.float64(ni).seq!(1)
    right = CArray.float64(nj).seq!(1)
    result = CArray.float64(ni, nj)
    CArray.jit_contract { |i, j| result[i,j] = left[i] * right[j] }
    assert_equal((0...ni).map { |i| (0...nj).map { |j| left[i] * right[j] } },
                 result.to_a)
  end

  def test_the_sum_starts_from_a_zero_of_the_summand_type
    left = CArray.int64(2, 3).seq!(1)
    right = CArray.int64(3, 2).seq!(1)
    result = CArray.int64(2, 2)
    CArray.jit_contract { |i, j, k| result[i,j] = left[i,k] * right[k,j] }
    expected = (0...2).map { |i|
      (0...2).map { |j| (0...3).sum { |k| left[i,k] * right[k,j] } } }
    assert_equal(expected, result.to_a)
  end

  # ---- what it refuses ----

  def test_axes_of_different_extents
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(5, 2)
    c = CArray.float64(3, 2)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, j, k| c[i,j] = a[i,k] * b[k,j] }
    end
    assert_match(/`k` addresses axes of different extents/, error.message)
    assert_match(/`a` axis 1 is 4/, error.message)
    assert_match(/axis 0 is 5/, error.message)
  end

  def test_an_array_that_is_both_written_and_read
    values = CArray.float64(4).seq!
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k| values[i] = values[k] * 2.0 }
    end
    assert_match(/recurrence rather than a contraction/, error.message)
  end

  def test_more_than_one_assignment
    a = CArray.float64(3, 4).seq!(1)
    first = CArray.float64(3)
    second = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k| first[i] = a[i,k]; second[i] = a[i,k] }
    end
    assert_match(/a contraction is one expression/, error.message)
  end

  def test_an_offset_on_the_left
    a = CArray.float64(4).seq!(1)
    out = CArray.float64(4)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i| out[i+1] = a[i] }
    end
    assert_match(/writes the cell it is on, with no offset/, error.message)
  end

  def test_a_repeated_index_on_the_left
    a = CArray.float64(4, 4).seq!(1)
    b = CArray.float64(4, 4).seq!(2)
    out = CArray.float64(4, 4)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, j| out[i,i] = a[i,j] * b[j,i] }
    end
    assert_match(/an index can walk one of its axes only/, error.message)
  end

  # A captured integer pins an axis, so a contraction can be taken row by row
  # from an ordinary Ruby loop.  Its value is an argument, not part of the
  # kernel, so one compiled kernel serves every row.
  def test_a_contraction_per_row
    rows, columns = 5, 4
    a = CArray.float64(rows, columns).seq!(1)
    b = CArray.float64(rows, columns).seq!(2)
    out = CArray.float64(rows)

    CArray::JIT.clear_registry
    rows.times { |i| out[i] = CArray.jit_contract { |k| a[i, k] * b[i, k] }[0] }

    assert_equal((0...rows).map { |i| (0...columns).sum { |k| a[i,k] * b[i,k] } },
                 out.to_a)
    assert_equal(1, CArray::JIT.registry.size,
                 "the pinned position is an argument, not part of the kernel")
  end

  def test_a_pinned_subscript_may_be_an_expression
    a = CArray.float64(4, 3).seq!(1)
    b = CArray.float64(4, 3).seq!(2)
    row = 1
    result = CArray.jit_contract { |k| a[row + 1, k] * b[row + 1, k] }
    assert_equal((0...3).sum { |k| a[2,k] * b[2,k] }, result[0])
  end

  def test_a_pinned_position_outside_the_array
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(3, 4).seq!(2)
    row = 99
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |k| a[row, k] * b[row, k] }
    end
    assert_match(/indexed at position 99 on axis 0, which has an extent of 3/,
                 error.message)
  end

  # An axis read at two independent positions -- `c[p,a] * c[p,b]` -- is how a
  # covariance is written, and for a while it was refused for no better reason
  # than that the analysis kept one index per axis.
  def test_an_axis_may_be_walked_by_two_indices
    c = CArray.float64(5, 3).seq!(1)
    gram = CArray.jit_contract { |a, b, p| c[p,a] * c[p,b] }
    assert_equal([3, 3], gram.shape)
    expected = (0...3).map { |a| (0...3).map { |b| (0...5).sum { |p| c[p,a] * c[p,b] } } }
    assert_equal(expected, gram.to_a)
  end

  def test_the_two_indices_may_be_summed_rather_than_free
    c = CArray.float64(4, 3).seq!(1)
    m = CArray.float64(3, 3).seq!(2)
    # a and b both appear twice, so both are summed: c' M c, summed over rows.
    result = CArray.jit_contract { |p, a, b| c[p,a] * m[a,b] * c[p,b] }
    expected = (0...4).sum { |p|
      (0...3).sum { |a| (0...3).sum { |b| c[p,a] * m[a,b] * c[p,b] } } }
    assert_in_delta(expected, result[0], 1e-9)
  end

  def test_the_extents_of_both_indices_come_from_the_axis
    c = CArray.float64(5, 3).seq!(1)
    weight = CArray.float64(3, 4).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |a, b, p| c[p,a] * c[p,b] * weight[a,b] }
    end
    assert_match(/`b` addresses axes of different extents: /, error.message)
  end

  # The analyzer compares the names a block gave its arrays, and two names
  # may be one array -- `y = x`, or a view of something being read. Then a
  # cell written is a cell a later one reads, and the answer depends on the
  # order the loop took.
  def test_one_array_under_two_names_is_still_a_recurrence
    b = CArray.float64(3, 3).seq!(1)
    written = CArray.float64(3, 3).seq!(1)
    same = written
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, j, k| same[i,j] = written[i,k] * b[k,j] }
    end
    assert_match(/are the same array, which this both writes and reads/,
                 error.message)
    assert_match(/jit_for/, error.message)
  end

  def test_writing_into_a_view_of_what_is_read
    b = CArray.float64(3, 3).seq!(1)
    source = CArray.float64(3, 3).seq!(1)
    view = source[nil, nil]
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, j, k| view[i,j] = source[i,k] * b[k,j] }
    end
    # Two names for one storage rather than one array: the message says
    # which, as the stencil's does, and says the test is the storage.
    assert_match(/are views of one array/, error.message)
    assert_match(/by the storage they share rather than by the cells/,
                 error.message)
  end

  # An index is the loop's, and the C would assign to the counter -- walking
  # the loop somewhere else, and out of the array for a value outside its
  # extent.  Ruby reads the same line as rebinding the parameter and runs the
  # loop unchanged, so the two do not mean the same thing.
  def test_assigning_to_an_index
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_for(3) { |i| i = 2; out[i] = 9.0 }
    end
    assert_match(/`i` is a loop index, and assigning to it here would move the loop/,
                 error.message)
  end

  def test_an_index_named_after_something_the_c_uses
    a = CArray.float64(3, 3).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |int, j, k| a[int,k] * a[k,j] }
    end
    assert_match(/`int` is a name the kernel's own C uses/, error.message)
  end

  def test_a_block_is_required
    error = assert_raises(CArray::JIT::Unsupported) { CArray.jit_contract }
    assert_match(/needs a block/, error.message)
  end

end

# The explicit form: the result's axes are named at the call site.
#
#   CArray.jit_contract(:p) { |k| x[p,k] * y[p,k] }
#
# That a repeated index is summed is the convention for *dimensions*,
# where two of them met is an inner product and there is no other reading.  An
# index that numbers things -- a point, a sample, a batch -- is not a
# dimension, and repeating it says "the same point" rather than "sum over
# points".  Naming the result's axes says which is meant: a named index is
# free however often it appears.  What a repetition means is unchanged, so a
# parameter is still summed by repeating.
class TestContractNamedAxes < Minitest::Test

  # The index that numbers the points stays free, though it appears twice.
  def test_a_quantity_per_point
    np, nk = 4, 3
    x = CArray.float64(np, nk).seq!(1)
    y = CArray.float64(np, nk).seq!(0.5)
    result = CArray.jit_contract(:p) { |k| x[p,k] * y[p,k] }

    assert_equal([np], result.shape)
    expected = (0...np).map { |p| (0...nk).sum { |k| x[p,k] * y[p,k] } }
    assert_equal(expected, result.to_a)
  end

  # The same term is the trace under the convention and the diagonal when the
  # axis is named -- which is the split einsum makes between `ii` and `ii->i`.
  def test_the_diagonal_beside_the_trace
    square = CArray.float64(4, 4).seq!(1)
    diagonal = CArray.jit_contract(:a) { square[a,a] }
    trace = CArray.jit_contract { |a| square[a,a] }

    assert_equal([4], diagonal.shape)
    assert_equal((0...4).map { |a| square[a,a] }, diagonal.to_a)
    assert_equal([1], trace.shape)
    assert_equal((0...4).sum { |a| square[a,a] }, trace[0])
  end

  # A batch of matrix products: `b` numbers the matrices and is not summed,
  # while `k` -- the block's one parameter -- is.
  def test_a_batch_of_products
    nb, ni, nk, nj = 2, 3, 4, 5
    left = CArray.float64(nb, ni, nk).seq!(1)
    right = CArray.float64(nb, nk, nj).seq!(0.5)
    result = CArray.jit_contract(:b, :i, :j) { |k| left[b,i,k] * right[b,k,j] }

    assert_equal([nb, ni, nj], result.shape)
    expected = (0...nb).map { |b|
      (0...ni).map { |i|
        (0...nj).map { |j| (0...nk).sum { |k| left[b,i,k] * right[b,k,j] } } } }
    assert_equal(expected, result.to_a)
  end

  # The argument list is the axis order, as the parameter list is under the
  # convention -- so naming the axes where the convention would have found
  # them anyway is how the result comes out in another order.
  def test_the_argument_order_gives_the_axis_order
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(4, 2).seq!(1)
    convention = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }
    named = CArray.jit_contract(:i, :j) { |k| a[i,k] * b[k,j] }
    swapped = CArray.jit_contract(:j, :i) { |k| a[i,k] * b[k,j] }

    assert_equal(convention.to_a, named.to_a)
    assert_equal([2, 3], swapped.shape)
    assert_equal(convention.transpose.to_a, swapped.to_a)
  end

  # With every index named there is nothing left to sum, and the block takes
  # no parameters at all.
  def test_every_index_named_sums_nothing
    x = CArray.float64(2, 3).seq!(1)
    result = CArray.jit_contract(:p, :k) { x[p,k] * x[p,k] }
    assert_equal([2, 3], result.shape)
    assert_equal(x.to_a.map { |row| row.map { |v| v * v } }, result.to_a)
  end

  # Assigning into an array of your own says where the result goes, as it
  # does under the convention.
  def test_the_assigned_form
    nb, ni, nk, nj = 2, 3, 4, 2
    left = CArray.float64(nb, ni, nk).seq!(1)
    right = CArray.float64(nb, nk, nj).seq!(0.5)
    out = CArray.float64(nb, ni, nj)
    CArray.jit_contract(:b, :i, :j) { |k| out[b,i,j] = left[b,i,k] * right[b,k,j] }

    expected = CArray.jit_contract(:b, :i, :j) { |k| left[b,i,k] * right[b,k,j] }
    assert_equal(expected.to_a, out.to_a)
  end

  def test_the_named_form_keeps_integers_integral
    square = CArray.int64(3, 3).seq!(1)
    diagonal = CArray.jit_contract(:a) { square[a,a] }
    assert_equal("int64", diagonal.data_type_name)
    assert_equal([1, 5, 9], diagonal.to_a)
  end

  # A missing cell is missing in whatever the sum over it reaches.
  def test_a_masked_cell
    x = CArray.float64(2, 3).seq!(1)
    x[0,1] = UNDEF
    result = CArray.jit_contract(:p) { |k| x[p,k] * x[p,k] }
    assert_equal(UNDEF, result[0])
    assert_equal((0...3).sum { |k| x[1,k] * x[1,k] }, result[1])
  end

  # The naming is not part of the block's source, so it has to be part of what
  # the cache keeps kernels apart by.
  def test_the_same_block_under_two_namings
    x = CArray.float64(2, 3).seq!(1)
    2.times do
      assert_equal([2], CArray.jit_contract(:p) { |k| x[p,k] * x[p,k] }.shape)
      assert_equal([2, 3], CArray.jit_contract(:p, :k) { x[p,k] * x[p,k] }.shape)
      assert_equal([1], CArray.jit_contract { |p, k| x[p,k] * x[p,k] }.shape)
    end
  end

  # An index is one thing or the other: an axis of the result, or summed.
  def test_an_index_named_and_also_a_parameter
    x = CArray.float64(2, 3).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract(:p) { |p, k| x[p,k] * x[p,k] }
    end
    assert_match(/`p` is named as an axis of the result and again as a block parameter/,
                 error.message)
  end

  # Naming one axis names them all: a free index left out of the list has
  # nowhere to go, and nothing may put it back but the list itself.
  # Naming the axes names all of them, so a list that leaves `j` out is not
  # a partial list: it says `j` is summed.  What comes back has one axis, and
  # is the row sums of the product.
  def test_a_list_that_leaves_an_index_out_sums_it
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(4, 2).seq!(1)
    product = CArray.jit_contract(:i, :j) { |k| a[i,k] * b[k,j] }
    assert_equal(product.sum(axis: 1).to_a,
                 CArray.jit_contract(:i) { |k, j| a[i,k] * b[k,j] }.to_a)
  end

  # Where the left-hand side has the axis, though, the list is short of the
  # result rather than saying anything about `j`, and that is refused -- the
  # left-hand side is what makes it visible.
  def test_a_list_short_of_the_left_hand_side
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(4, 2).seq!(1)
    out = CArray.float64(3, 2)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract(:i) { |k, j| out[i,j] = a[i,k] * b[k,j] }
    end
    assert_match(/`j` is an axis of the left-hand side and was not named/,
                 error.message)
    assert_match(/CArray\.jit_contract\(:i, :j\)/, error.message)
  end

  def test_a_named_axis_that_names_no_axis
    a = CArray.float64(3, 4).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract(:q, :i) { |k| a[i,k] }
    end
    assert_match(/`q` names no axis here/, error.message)
  end

  def test_the_extents_still_come_from_the_axes
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(2, 4).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract(:p) { |k| a[p,k] * b[p,k] }
    end
    assert_match(/`p` addresses axes of different extents: /, error.message)
  end

  def test_the_arguments_are_symbols
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract("p") { |k| k }
    end
    assert_match(/named as symbols/, error.message)
  end

  def test_an_axis_named_twice
    x = CArray.float64(2, 3).seq!(1)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract(:p, :p) { |k| x[p,k] * x[p,k] }
    end
    assert_match(/`p` names more than one axis of the result/, error.message)
  end

  # Naming the result's axes says which indices are free, and says it of all
  # of them: a parameter left out of the list is summed whether it repeats or
  # not.  That is `"ik->i"`, which the convention alone cannot say -- and
  # `sum(axis:)` is the faster way to write it, being a reduction rather than
  # a contraction.
  def test_a_lone_parameter_is_summed_where_a_list_was_given
    a = CArray.float64(3, 4).seq!(1)
    assert_equal(a.sum(axis: 1).to_a,
                 CArray.jit_contract(:i) { |k| a[i,k] }.to_a)
  end

  # And with nothing named the convention decides instead, where an index at
  # one position is free and must be on the left.
  def test_a_lone_index_is_free_where_nothing_was_named
    a = CArray.float64(3, 4).seq!(1)
    assert_equal(a.to_a, CArray.jit_contract { |i, k| a[i,k] }.to_a)
  end

  # Where the convention refuses, it says what naming the axis would do.
  def test_the_conventions_refusal_points_here
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(3, 4).seq!(2)
    out = CArray.float64(3)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, k| out[i] = a[i,k] * b[i,k] }
    end
    assert_match(/`i` is repeated on the right, so it is summed over/,
                 error.message)
    assert_match(/CArray\.jit_contract\(:i\)/, error.message)
  end

  # The hint names the whole left-hand side, which is what the result's axes
  # are -- not only the index the convention tripped over.
  def test_the_refusal_names_every_axis_of_the_result
    a = CArray.float64(3, 4).seq!(1)
    b = CArray.float64(3, 4).seq!(2)
    v = CArray.float64(2).seq!(1)
    out = CArray.float64(3, 2)
    error = assert_raises(CArray::JIT::Unsupported) do
      CArray.jit_contract { |i, j, k| out[i,j] = a[i,k] * b[i,k] * v[j] }
    end
    assert_match(/CArray\.jit_contract\(:i, :j\)/, error.message)
  end

  # A contraction with nothing to assign into is read twice: once by the
  # probe, which sizes and types the result, and once by the compile.  The
  # probe was not given the functions the summand calls, so a call it was
  # meant to compile was refused as an unsupported method -- in the probe,
  # before the compile that would have taken it.
  def test_a_compiled_function_in_the_summand
    left = CArray.float64(3, 2).seq!(1.0)
    right = CArray.float64(2, 2).seq!(1.0)
    square = CArray.jit_function("double (*)(double)") { |x| x * x }
    result = CArray.jit_contract { |i, j, k| square.call(left[i, k]) * right[k, j] }
    reference = CArray.float64(3, 2)
    3.times { |i|
      2.times { |j|
        reference[i, j] = (0...2).sum { |k| (left[i, k] ** 2) * right[k, j] }
      }
    }
    assert_equal(reference.to_a, result.to_a)
    assert_equal("float64", result.data_type_name)

    # And what the function hands back types the result it is collected into.
    whole = CArray.jit_function("int32_t (*)(double)") { |x| x.floor }
    counted = CArray.jit_contract { |i, k| whole.call(left[i, k]) * right[k, 0] }
    assert_equal("float64", counted.data_type_name)
    assert_equal([1.0 + 2.0 * 3.0, 3.0 + 4.0 * 3.0, 5.0 + 6.0 * 3.0],
                 counted.to_a)
  end

  # A contraction is one expression -- which is why it takes no local array
  # either -- so a local assigned before the summand is refused, saying that.
  # What said it before was the type assignment: the accumulator's zero is
  # taken from the summand and stands above the loop the local is assigned
  # in, so the local looked read before it was assigned.
  def test_a_local_assigned_before_the_summand_says_why
    left = CArray.float64(3, 2).seq!(1.0)
    right = CArray.float64(2, 2).seq!(1.0)
    into = CArray.float64(3, 2)
    [-> { CArray.jit_contract { |i, j, k| u = left[i, k]; u * right[k, j] } },
     -> { CArray.jit_contract { |i, j, k| u = left[i, k]; into[i, j] = u * right[k, j] } }
    ].each do |spelling|
      error = assert_raises(CArray::JIT::Unsupported) { spelling.call }
      assert_match(/`u` is assigned before the summand/, error.message)
      assert_match(/a contraction is one expression/, error.message)
      refute_match(/read before it is assigned/, error.message)
    end
  end

  # A contraction counts the positions an index is read at.  An index inside
  # a subscript the kernel works out sits on an axis of the array doing the
  # gathering, and counting it either way decides something the notation does
  # not say -- so it is refused, and the same loop written with jit_for runs.
  def test_an_index_inside_a_computed_subscript_is_refused
    order = CA_INT32([0, 2, 1, 3])
    matrix = CArray.float64(3, 4).seq!(1.0)
    vector = CArray.float64(4).seq!(1.0)
    into = CArray.float64(3)
    [-> { CArray.jit_contract { |i, k| matrix[i, order[k]] * vector[k] } },
     -> { CArray.jit_contract { |i, k| into[i] = matrix[i, order[k]] * vector[k] } },
     -> { CArray.jit_contract { |i, k| matrix[i, k] * vector[order[i]] } }
    ].each do |spelling|
      error = assert_raises(CArray::JIT::Unsupported) { spelling.call }
      assert_match(/stands inside a subscript the kernel works out/, error.message)
      assert_match(/jit_for/, error.message)
    end

    # The plain product it would be without the gather is untouched.
    assert_equal([30.0, 70.0, 110.0],
                 CArray.jit_contract { |i, k| matrix[i, k] * vector[k] }.to_a)

    # And the loop the refusal names gives the answer the gather asked for.
    result = CArray.float64(3)
    CArray.jit_for(3) { |i|
      total = 0.0
      (0...4).each { |k| total = total + matrix[i, order[k]] * vector[k] }
      result[i] = total
    }
    reference = (0...3).map { |i| (0...4).sum { |k| matrix[i, order[k]] * vector[k] } }
    assert_equal(reference, result.to_a)
  end

end
