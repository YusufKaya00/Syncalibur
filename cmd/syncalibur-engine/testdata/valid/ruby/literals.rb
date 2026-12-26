# frozen_string_literal: true
re = /["'(]/
list = %w[a b ( ]
text = %q(it's (nested) here)
doc = <<~TEXT
  don't stop (
  #{list.map { |x| "<#{x}>" }.join(", ")}
TEXT
char = ?(
puts re, text, doc, char if __FILE__ == $0
__END__
anything (goes here
