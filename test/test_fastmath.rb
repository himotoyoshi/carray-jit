require_relative "test_helper"
require "rbconfig"

# `fastmath` is the licence for a kernel to differ in its last bits from the
# Ruby loop.  It is two things: a reduction split into partial sums, which
# test_reassociation.rb covers, and the math functions in their vector forms,
# which is here.
#
# The vector forms exist on x86_64 Linux with glibc and nowhere else, so on
# every other platform these tests say that nothing changed.
class TestFastmath < Minitest::Test

  VectorMath = CArray::JIT::VectorMath

  # How far a vector form may be from the scalar one, as a multiple of the
  # spacing of doubles at the answer.  The largest measured was 4.
  NEARNESS = 8

  def assert_near (expected, actual, message = nil)
    spacing = expected.abs * Float::EPSILON
    assert_operator (expected - actual).abs, :<=, NEARNESS * spacing, message
  end

  def test_the_word_before_this_one_is_not_taken
    a = CArray.float64(4)
    assert_raises(ArgumentError) {
      CArray.jit_for(4, reassociate: false) { |i| a[i] = 1.0 }
    }
    refute_respond_to CArray::JIT, :reassociate
  end

  def test_it_is_true_unless_the_environment_says_otherwise
    # nil is "not said", which is what a process starts with.
    CArray::JIT.fastmath = nil
    assert_equal ENV["CARRAY_JIT_FASTMATH"] != "0", CArray::JIT.fastmath
  end

  def test_the_vector_forms_are_only_where_they_were_measured
    linux_x86_64 = RbConfig::CONFIG["host_os"] =~ /linux/ &&
                   RbConfig::CONFIG["host_cpu"] == "x86_64"
    refute VectorMath.available? unless linux_x86_64
    if VectorMath.available?
      names = VectorMath.functions.map(&:first)
      # The ones every libmvec has had.
      %w[exp log sin cos pow].each { |name| assert_includes names, name }
      assert_equal ["-lmvec"], VectorMath.link_flags
    else
      assert_empty VectorMath.functions
      assert_empty VectorMath.link_flags
      assert_equal "", VectorMath.declarations
    end
  end

  # The declarations are what makes the compiler call a vector form, so
  # where they are is where the licence was taken.
  def test_a_kernel_declares_them_only_with_the_licence
    source = CArray.float64(64) { |i| i * 0.125 }
    result = CArray.float64(64)
    fast = CArray.jit_for(64, fastmath: true) { |i|
      result[i] = Math.exp(source[i])
    }
    exact = CArray.jit_for(64, fastmath: false) { |i|
      result[i] = Math.exp(source[i])
    }
    assert_equal VectorMath.available?, fast.c_source.include?("simd(")
    refute_includes exact.c_source, "simd("
  end

  def test_a_kernel_that_calls_no_math_function_declares_nothing
    source = CArray.float64(64) { |i| i * 0.125 }
    result = CArray.float64(64)
    kernel = CArray.jit_for(64, fastmath: true) { |i|
      result[i] = source[i] * 2.0 + 1.0
    }
    refute_includes kernel.c_source, "simd("
  end

  def test_without_the_licence_the_answer_is_the_scalar_functions
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    result = CArray.float64(1003)
    CArray.jit_for(1003, fastmath: false) { |i|
      result[i] = Math.exp(source[i] * 0.1) + Math.sin(source[i]) +
                  Math.log(source[i]) + source[i] ** 1.5
    }
    1003.times do |i|
      x = source[i]
      expected = Math.exp(x * 0.1) + Math.sin(x) + Math.log(x) + x ** 1.5
      assert_equal [expected].pack("E"), [result[i]].pack("E"), "cell #{i}"
    end
  end

  # One function per kernel, so that a difference is one function's.  The
  # length is not a multiple of any vector width, which leaves a tail.
  def test_with_the_licence_the_answer_is_near_the_scalar_functions
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    result = CArray.float64(1003)
    CArray.jit_for(1003, fastmath: true) { |i| result[i] = Math.exp(source[i] * 0.1) }
    1003.times { |i| assert_near Math.exp(source[i] * 0.1), result[i], "exp, cell #{i}" }
    CArray.jit_for(1003, fastmath: true) { |i| result[i] = Math.log(source[i]) }
    1003.times { |i|
      expected = Math.log(source[i])
      # Near a zero of the function the spacing is that of the argument.
      next if expected.abs < 1.0e-3
      assert_near expected, result[i], "log, cell #{i}"
    }
    CArray.jit_for(1003, fastmath: true) { |i| result[i] = Math.cos(source[i] * 0.05) }
    1003.times { |i| assert_near Math.cos(source[i] * 0.05), result[i], "cos, cell #{i}" }
    CArray.jit_for(1003, fastmath: true) { |i| result[i] = source[i] ** 1.5 }
    1003.times { |i| assert_near source[i] ** 1.5, result[i], "pow, cell #{i}" }
  end

  def test_nan_and_infinity_are_what_they_were
    source = CArray.float64(16) { |i| i.to_f }
    source[3] = Float::NAN
    source[5] = Float::INFINITY
    source[6] = -Float::INFINITY
    source[7] = -1.0
    result = CArray.float64(16)
    CArray.jit_for(16, fastmath: true) { |i| result[i] = Math.exp(source[i]) }
    assert result[3].nan?
    assert_equal Float::INFINITY, result[5]
    assert_equal 0.0, result[6]
    CArray.jit_for(16, fastmath: true) { |i| result[i] = Math.log(source[i]) }
    assert result[3].nan?
    assert_equal Float::INFINITY, result[5]
    assert result[7].nan?
    assert_equal(-Float::INFINITY, result[0])
  end

  def exponentials (source)
    CArray.jit_map { Math.exp(source * 0.1) }
  end

  # A call that does not say follows the process.  The same block is called
  # under both settings, so this is also what says a
  # kernel compiled under one is not handed out under the other.
  def test_the_process_setting_reaches_the_other_kernels
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    CArray::JIT.fastmath = true
    fast = exponentials(source)
    CArray::JIT.fastmath = false
    exact = exponentials(source)
    CArray::JIT.fastmath = true
    again = exponentials(source)
    1003.times do |i|
      expected = Math.exp(source[i] * 0.1)
      assert_equal [expected].pack("E"), [exact[i]].pack("E"), "cell #{i}"
      assert_near expected, fast[i], "cell #{i}"
      assert_equal [fast[i]].pack("E"), [again[i]].pack("E"), "cell #{i}"
    end
  end

  def exact_bits? (source, result)
    1003.times.all? { |i|
      [Math.exp(source[i] * 0.1)].pack("E") == [result[i]].pack("E")
    }
  end

  def assert_exponentials_near (source, result, what)
    1003.times { |i|
      assert_near Math.exp(source[i] * 0.1), result[i], "#{what}, cell #{i}"
    }
  end

  def each_under (source, result, licence)
    CArray.jit_each(fastmath: licence) { result = Math.exp(source * 0.1) }
  end

  # What a call says outranks the process, in both directions.
  def test_jit_each_takes_the_licence_per_call
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    result = CArray.float64(1003)
    CArray::JIT.fastmath = false
    fast = each_under(source, result, true)
    assert_equal VectorMath.available?, fast.c_source.include?("simd(")
    assert_exponentials_near source, result, "jit_each"
    CArray::JIT.fastmath = true
    exact = each_under(source, result, false)
    refute_includes exact.c_source, "simd("
    assert exact_bits?(source, result)
    # One block, two kernels: the plan of the one is not the other's.
    again = each_under(source, result, true)
    assert_same fast, again
  end

  def map_under (source, licence)
    CArray.jit_map(fastmath: licence) { Math.exp(source * 0.1) }
  end

  def test_jit_map_takes_the_licence_per_call
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    CArray::JIT.fastmath = true
    assert exact_bits?(source, map_under(source, false))
    CArray::JIT.fastmath = false
    assert_exponentials_near source, map_under(source, true), "jit_map"
    assert exact_bits?(source, map_under(source, nil))
  end

  def test_jit_stencil_takes_the_licence_per_call
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    CArray::JIT.fastmath = true
    exact = CArray.jit_stencil(source, border: :clamp, fastmath: false) { |w|
      Math.exp(w[0] * 0.1)
    }
    assert exact_bits?(source, exact)
    CArray::JIT.fastmath = false
    fast = CArray.jit_stencil(source, border: :clamp, fastmath: true) { |w|
      Math.exp(w[0] * 0.1)
    }
    assert_exponentials_near source, fast, "jit_stencil"
  end

  # A contraction takes both halves: the order of the sum and the functions.
  def test_jit_contract_takes_the_licence_per_call
    left = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    right = CArray.float64(1003) { |i| 1.0 / (i + 1) }
    serial = 0.0
    1003.times { |k| serial += Math.exp(left[k] * 0.1) * right[k] }
    CArray::JIT.fastmath = true
    exact = CArray.jit_contract(fastmath: false) { |k|
      Math.exp(left[k] * 0.1) * right[k]
    }
    assert_equal [serial].pack("E"), [exact[0]].pack("E")
    CArray::JIT.fastmath = false
    fast = CArray.jit_contract(fastmath: true) { |k|
      Math.exp(left[k] * 0.1) * right[k]
    }
    assert_in_epsilon serial, fast[0], 1.0e-12
  end

  def exponential_function (licence)
    CArray.jit_function("void (*)(double *out, const double *x, int64_t n)",
                        fastmath: licence) { |out, x, n|
      i = 0
      while i < n
        out[i] = Math.exp(x[i] * 0.1)
        i += 1
      end
    }
  end

  # A function compiled on its own has loops of its own.  The answer is
  # taken when it is compiled and stays with it.
  def test_a_function_takes_the_licence_when_it_is_compiled
    source = CArray.float64(1003) { |i| 0.001 + i * 0.0173 }
    result = CArray.float64(1003)
    CArray::JIT.fastmath = false
    fast = exponential_function(true)
    exact = exponential_function(nil)
    CArray::JIT.fastmath = true
    assert_equal VectorMath.available?, fast.c_source.include?("simd(")
    refute_includes exact.c_source, "simd("
    fast.call(result, source, 1003)
    assert_exponentials_near source, result, "function"
    exact.call(result, source, 1003)
    assert exact_bits?(source, result)
    # Where there are no vector forms the two are one function.
    assert_same fast, exact unless VectorMath.available?
    assert_same fast, exponential_function(true)
  end

end
