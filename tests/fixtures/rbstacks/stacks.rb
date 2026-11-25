# A module function and a small stateful class.
module Stacks
  module_function

  # @param x [Float]
  # @return [Float]
  def half(x)
    x / 2.0
  end

  class Stack
    # @param capacity [Integer]
    def initialize(capacity = 8)
      raise ArgumentError, "capacity must be at least 1" if capacity < 1
      @items = []
      @capacity = capacity
    end

    # @param item [String]
    # @return [Integer]
    def push(item)
      raise IndexError, "stack is full" if @items.size >= @capacity
      @items << item
      @items.size
    end

    # @return [String, nil]
    def pop
      @items.pop
    end

    # @return [String, nil]
    def peek
      @items.last
    end

    # @return [Integer]
    def size
      @items.size
    end

    def self.make
      new(8)
    end

    private

    def secret
      1
    end
  end
end
