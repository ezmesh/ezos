# Calculator

Open Apps > Calculator. Type an expression and press Enter, for example
`12.5*(3+4)/2`. The result shows up to 12 significant digits; very large
or small values use scientific notation. `ans` holds the last successful
result (initially 0) without display rounding. Arithmetic uses the
firmware's 32-bit Lua floats (about 7 reliable decimal digits); displaying
12 digits does not increase that precision.

Use `+ - * / ^ %` and parentheses. `%` is modulo, not percent.
Powers associate right to left: `2^3^2` is 512. Powers bind more tightly
than unary minus: `-2^2` is -4. Decimal scientific input such as `1e-3`
is accepted. Multiplication must be explicit (`2*pi`, not `2pi`).

Constants: `pi`, `e`. Functions require parentheses:
`sqrt abs round floor ceil sin cos tan log ln`.
Trigonometry uses radians. `log` is base 10; `ln` is natural logarithm.
`round` rounds ties away from zero.

The keypad provides the awkward symbols, `ans`, delete and equals.
Touch a key, or move Left/Right with the trackball and press Enter to
activate the selected key. Typing selects equals again, so Enter after
typing evaluates the expression. Up/Down recalls earlier expressions;
Down past the newest restores your draft.

Backspace deletes one character; on an empty input it exits. Errors keep
the expression for correction and leave `ans` unchanged. The last 50
successful expressions stay in memory until you close the calculator.
Input is limited to 256 characters and 32 nested operations. Nothing is
saved to flash or sent over the mesh.
