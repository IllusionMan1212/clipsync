package clipcore

// A deliberately small QR encoder: version 5, error correction L, byte mode,
// mask 0. That holds 106 bytes, and a pairing code needs at most 95.
QR_SIZE     :: 37
QR_CAPACITY :: 106

@(private) QR_DATA :: 108
@(private) QR_ECC  :: 26

QR :: [QR_SIZE][QR_SIZE]bool // [y][x], true is dark

qr_encode :: proc(text: string) -> (qr: QR, ok: bool) {
	if len(text) > QR_CAPACITY { return }

	// Mode nibble 0100, then an 8 bit length, then the bytes, all shifted by a nibble.
	code: [QR_DATA + QR_ECC]byte
	n := len(text)
	code[0] = 0x40 | u8(n >> 4)
	code[1] = u8(n << 4)
	for i in 0 ..< n {
		code[i + 1] |= text[i] >> 4
		code[i + 2] = text[i] << 4
	}
	for i in n + 2 ..< QR_DATA { code[i] = 0xEC if (i - n) % 2 == 0 else 0x11 }
	reed_solomon(code[:QR_DATA], code[QR_DATA:])

	used: QR
	set :: proc(qr, used: ^QR, x, y: int, dark: bool) {
		qr[y][x] = dark
		used[y][x] = true
	}

	for i in 0 ..< QR_SIZE { // Timing patterns.
		set(&qr, &used, i, 6, i % 2 == 0)
		set(&qr, &used, 6, i, i % 2 == 0)
	}
	for c in ([3][2]int{{3, 3}, {QR_SIZE - 4, 3}, {3, QR_SIZE - 4}}) { // Finders and separators.
		for dy in -4 ..= 4 {
			for dx in -4 ..= 4 {
				x, y := c.x + dx, c.y + dy
				if x < 0 || y < 0 || x >= QR_SIZE || y >= QR_SIZE { continue }
				d := max(abs(dx), abs(dy))
				set(&qr, &used, x, y, d != 2 && d != 4)
			}
		}
	}
	for dy in -2 ..= 2 { // The one alignment pattern, centred on 30,30.
		for dx in -2 ..= 2 { set(&qr, &used, 30 + dx, 30 + dy, max(abs(dx), abs(dy)) != 1) }
	}

	FORMAT :: 0b111011111000100 // Level L, mask 0.
	bit :: proc(i: int) -> bool { return (FORMAT >> uint(i)) & 1 != 0 }
	for i in 0 ..< 6 { set(&qr, &used, 8, i, bit(i)) }
	set(&qr, &used, 8, 7, bit(6))
	set(&qr, &used, 8, 8, bit(7))
	set(&qr, &used, 7, 8, bit(8))
	for i in 9 ..< 15 { set(&qr, &used, 14 - i, 8, bit(i)) }
	for i in 0 ..< 8 { set(&qr, &used, QR_SIZE - 1 - i, 8, bit(i)) }
	for i in 8 ..< 15 { set(&qr, &used, 8, QR_SIZE - 15 + i, bit(i)) }
	set(&qr, &used, 8, QR_SIZE - 8, true)

	// Data zigzags up and down in two-module columns, skipping the timing column.
	index := 0
	for right := QR_SIZE - 1; right >= 1; right -= 2 {
		if right == 6 { right = 5 }
		for step in 0 ..< QR_SIZE {
			upward := (right + 1) & 2 == 0
			y := QR_SIZE - 1 - step if upward else step
			for x in ([2]int{right, right - 1}) {
				if used[y][x] { continue }
				dark := false
				if index < len(code) * 8 {
					dark = (code[index / 8] >> uint(7 - index % 8)) & 1 != 0
					index += 1
				}
				qr[y][x] = dark != ((x + y) % 2 == 0)
			}
		}
	}
	return qr, true
}

@(private)
reed_solomon :: proc(data, ecc: []byte) {
	mul :: proc(x, y: byte) -> byte {
		z := 0
		for i := 7; i >= 0; i -= 1 {
			z = (z << 1) ~ ((z >> 7) * 0x11D)
			z ~= int((y >> uint(i)) & 1) * int(x)
		}
		return byte(z)
	}
	generator: [QR_ECC]byte
	generator[QR_ECC - 1] = 1
	root: byte = 1
	for _ in 0 ..< QR_ECC {
		for j in 0 ..< QR_ECC {
			generator[j] = mul(generator[j], root)
			if j + 1 < QR_ECC { generator[j] ~= generator[j + 1] }
		}
		root = mul(root, 2)
	}
	for b in data {
		factor := b ~ ecc[0]
		copy(ecc, ecc[1:])
		ecc[QR_ECC - 1] = 0
		for g, i in generator { ecc[i] ~= mul(g, factor) }
	}
}
