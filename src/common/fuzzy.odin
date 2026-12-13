package common

import "core:strings"

/*
	Ported from https://github.com/llvm/llvm-project/blob/master/clang-tools-extra/clangd/FuzzyMatch.cpp
*/

max_pattern :: 63
max_word :: 256

awful_score :: -(1 << 13)
perfect_bonus :: 4
miss :: 0
match :: 1

FuzzyCharTypeSet :: u8

FuzzyCharRole :: enum (u8) {
	Unknown   = 0, // Stray control characters or impossible states.
	Tail      = 1, // Part of a word segment, but not the first character.
	Head      = 2, // The first character of a word segment.
	Separator = 3, // Punctuation characters that separate word segments.
}

FuzzyCharType :: enum (u8) {
	Empty       = 0, // Before-the-start and after-the-end (and control chars).
	Lower       = 1, // Lowercase letters, digits, and non-ASCII bytes.
	Upper       = 2, // Uppercase letters.
	Punctuation = 3, // ASCII punctuation (including Space)
}

FuzzyScore :: i16

FuzzyMatcher :: struct {
	pattern:              string,
	lower_pattern:        string,
	pattern_count:        int,
	pattern_mask:         u64,
	pattern_type_set:     FuzzyCharTypeSet,
	pattern_single_case:  bool,
	pattern_role:         [max_pattern]FuzzyCharRole,
	score_scale:          f32,
	word:                 string,
	lower_word:           string,
	word_count:           int,
	word_type_set:        FuzzyCharTypeSet,
	word_role:            [max_word]FuzzyCharRole,
}

FuzzyScoreTable :: [(max_pattern + 1) * (max_word + 1) * 2]FuzzyScore

// The score table is large and every match rewrites the cells it reads, so one per thread is enough.
@(thread_local)
fuzzy_score_table: FuzzyScoreTable

@(thread_local)
fuzzy_lower_buffer: [max_word]u8

//odinfmt: disable
char_roles: []u8 = {
	// clang-format off
	//         Curr= Empty Lower Upper Separ
	/*Prev=Empty */0x00,0xaa,0xaa,0xff, // At start, Lower|Upper->Head
	/*Prev=Lower */0x00,0x55,0xaa,0xff, // In word, Upper->Head;Lower->Tail
	/*Prev=Upper */0x00,0x55,0x59,0xff, // Ditto, but U(U)U->Tail
	/*Prev=Separ */0x00,0xaa,0xaa,0xff, // After separator, like at start
	// clang-format on
}

char_types: []u8 = {
	0x00,0x00,0x00,0x00, // Control characters
	0x00,0x00,0x00,0x00, // Control characters
	0xff,0xff,0xff,0xff, // Punctuation
	0x55,0x55,0xf5,0xff, // Numbers->Lower, more Punctuation.
	0xab,0xaa,0xaa,0xaa, // @ and A-O
	0xaa,0xaa,0xea,0xff, // P-Z, more Punctuation.
	0x57,0x55,0x55,0x55, // ` and a-o
	0x55,0x55,0xd5,0x3f, // p-z, Punctuation, DEL.
	0x55,0x55,0x55,0x55,0x55,0x55,0x55,0x55, // Bytes over 127 -> Lower.
	0x55,0x55,0x55,0x55,0x55,0x55,0x55,0x55, // (probably UTF-8).
	0x55,0x55,0x55,0x55,0x55,0x55,0x55,0x55,
	0x55,0x55,0x55,0x55,0x55,0x55,0x55,0x55,
}
//odinfmt: enable


make_fuzzy_matcher :: proc(pattern: string, allocator := context.temp_allocator) -> ^FuzzyMatcher {
	matcher := new(FuzzyMatcher, allocator)

	matcher.pattern_count = min(len(pattern), max_pattern)
	matcher.pattern = pattern[0:matcher.pattern_count]
	matcher.lower_pattern = strings.to_lower(matcher.pattern, allocator)
	if matcher.pattern_count > 0 {
		matcher.score_scale = 1 / cast(f32)(perfect_bonus * matcher.pattern_count)
	}

	matcher.pattern_type_set = fuzzy_calculate_roles(matcher.pattern, matcher.pattern_role[:matcher.pattern_count])
	matcher.pattern_single_case =
		(cast(uint)matcher.pattern_type_set == 1 << cast(uint)FuzzyCharType.Lower) ||
		(cast(uint)matcher.pattern_type_set == 1 << cast(uint)FuzzyCharType.Upper)
	matcher.pattern_mask = fuzzy_char_mask(matcher.lower_pattern)

	return matcher
}

fuzzy_acronym_matches :: proc(word: string, pattern: string) -> bool {
	if len(word) <= 1 {
		return false
	}

	acronym_length := 1
	for i := 1; i < len(word); i += 1 {
		if word[i - 1] == '_' {
			acronym_length += 1
		}
	}
	if acronym_length <= 1 || acronym_length != len(pattern) {
		return false
	}

	if word[0] != pattern[0] {
		return false
	}
	pattern_idx := 1
	for i := 1; i < len(word); i += 1 {
		if word[i - 1] == '_' {
			if word[i] != pattern[pattern_idx] {
				return false
			}
			pattern_idx += 1
		}
	}

	return true
}

fuzzy_match :: proc(matcher: ^FuzzyMatcher, word: string) -> (f32, int) {
	if !fuzzy_init(matcher, word) {
		return 0, 0
	}

	if matcher.pattern_count <= 0 {
		return 1, 1
	}

	if fuzzy_acronym_matches(word, matcher.pattern) {
		return 20, 1
	}

	fuzzy_build_graph(matcher)

	scores := &fuzzy_score_table
	best := max(
		fuzzy_score_get(scores, matcher.pattern_count, matcher.word_count, miss),
		fuzzy_score_get(scores, matcher.pattern_count, matcher.word_count, match),
	)

	if fuzzy_is_awful(best) {
		return 0.0, 0
	}

	score := matcher.score_scale * min(perfect_bonus * cast(f32)matcher.pattern_count, cast(f32)max(0, best))

	if matcher.word_count == matcher.pattern_count {
		score *= 2
	}

	return score, 1
}

fuzzy_is_awful :: proc(s: int) -> bool {
	return s < awful_score / 2
}

fuzzy_calculate_roles :: proc(text: string, roles: []FuzzyCharRole) -> FuzzyCharTypeSet {
	if len(text) != len(roles) {
		return 0
	}

	if len(text) == 0 {
		return 0
	}

	type: FuzzyCharType = cast(FuzzyCharType)fuzzy_packed_lookup(char_types, cast(uint)text[0])

	type_set: FuzzyCharTypeSet = cast(u8)(1 << cast(uint)type)

	types := type

	for i := 0; i < len(text) - 1; i += 1 {
		type = cast(FuzzyCharType)fuzzy_packed_lookup(char_types, cast(uint)text[i + 1])
		type_set |= 1 << cast(uint)type

		fuzzy_rotate(type, &types)

		roles[i] = cast(FuzzyCharRole)fuzzy_packed_lookup(char_roles, cast(uint)types)
	}

	fuzzy_rotate(.Empty, &types)

	roles[len(text) - 1] = cast(FuzzyCharRole)fuzzy_packed_lookup(char_roles, cast(uint)types)

	return type_set
}

fuzzy_rotate :: proc(t: FuzzyCharType, types: ^FuzzyCharType) {
	types^ = cast(FuzzyCharType)(((cast(uint)types^ << 2) | cast(uint)t) & 0x3f)
}

fuzzy_packed_lookup :: proc(data: $A/[]$T, i: uint) -> T {
	return (data[i >> 2] >> ((i & 3) * 2)) & 3
}

fuzzy_char_bit_table: [256]u64

@(init)
fuzzy_init_tables :: proc "contextless" () {
	for i in 0 ..< 256 {
		char := u8(i)
		if char >= 'A' && char <= 'Z' {
			char += 'a' - 'A'
		}
		if char >= 'a' && char <= 'z' {
			fuzzy_char_bit_table[i] = u64(1) << u64(char - 'a')
		} else if char >= '0' && char <= '9' {
			fuzzy_char_bit_table[i] = u64(1) << u64(26 + char - '0')
		} else {
			fuzzy_char_bit_table[i] = u64(1) << u64(36 + int(char) % 28)
		}
	}
}

fuzzy_char_bit :: proc(char: u8) -> u64 {
	return fuzzy_char_bit_table[char]
}

fuzzy_char_mask :: proc(text: string) -> u64 {
	mask: u64
	for i := 0; i < len(text); i += 1 {
		mask |= fuzzy_char_bit_table[text[i]]
	}
	return mask
}

// Returns a case-insensitive 64-bit bitmask of ASCII characters in text, or ~u64(0) if any byte is non-ASCII.
fuzzy_ascii_word_mask :: proc(text: string) -> u64 {
	limit := min(max_word, len(text))
	mask: u64
	for i := 0; i < limit; i += 1 {
		char := text[i]
		if char >= 0x80 {
			return ~u64(0)
		}
		mask |= fuzzy_char_bit_table[char]
	}
	return mask
}

fuzzy_init :: proc(matcher: ^FuzzyMatcher, word: string) -> bool {
	matcher.word = word
	matcher.word_count = min(max_word, len(word))

	if matcher.pattern_count > matcher.word_count {
		return false
	}

	if matcher.pattern_count == 0 {
		return true
	}

	word_part := word[:matcher.word_count]
	word_is_ascii := true
	word_mask: u64
	for i := 0; i < len(word_part); i += 1 {
		char := word_part[i]
		if char >= 0x80 {
			word_is_ascii = false
			break
		}
		word_mask |= fuzzy_char_bit_table[char]
		if char >= 'A' && char <= 'Z' {
			char += 'a' - 'A'
		}
		fuzzy_lower_buffer[i] = char
	}

	if word_is_ascii {
		if matcher.pattern_mask & ~word_mask != 0 {
			return false
		}
		matcher.lower_word = string(fuzzy_lower_buffer[:len(word_part)])
	} else {
		matcher.lower_word = strings.to_lower(word_part, context.temp_allocator)
		matcher.word_count = min(matcher.word_count, len(matcher.lower_word))
		if matcher.pattern_count > matcher.word_count {
			return false
		}
	}

	w, p := 0, 0

	for ; p != matcher.pattern_count; w += 1 {
		if w == matcher.word_count {
			return false
		}

		if matcher.lower_word[w] == matcher.lower_pattern[p] {
			p += 1
		}
	}

	matcher.word_type_set = fuzzy_calculate_roles(
		word[:matcher.word_count],
		matcher.word_role[:matcher.word_count],
	)

	return true
}

fuzzy_score_index :: #force_inline proc(pattern_idx: int, word_idx: int, last: int) -> int {
	return (pattern_idx * (max_word + 1) + word_idx) * 2 + last
}

fuzzy_score_get :: #force_inline proc(scores: ^FuzzyScoreTable, pattern_idx: int, word_idx: int, last: int) -> int {
	return int(scores[fuzzy_score_index(pattern_idx, word_idx, last)])
}

fuzzy_score_set :: #force_inline proc(scores: ^FuzzyScoreTable, pattern_idx: int, word_idx: int, last: int, score: int) {
	scores[fuzzy_score_index(pattern_idx, word_idx, last)] = FuzzyScore(score)
}

fuzzy_skip_penalty :: proc(matcher: ^FuzzyMatcher, w: int) -> int {
	if w == 0 { 	// Skipping the first character.
		return 3
	}

	if matcher.word_role[w] == .Head { 	// Skipping a segment.
		return 1
	}

	return 0
}

fuzzy_build_graph :: proc(matcher: ^FuzzyMatcher) {
	pattern_count := matcher.pattern_count
	word_count := matcher.word_count
	scores := &fuzzy_score_table

	fuzzy_score_set(scores, 0, 0, miss, 0)
	fuzzy_score_set(scores, 0, 0, match, awful_score)

	for w := 0; w < word_count; w += 1 {
		penalty := fuzzy_skip_penalty(matcher, w)
		fuzzy_score_set(scores, 0, w + 1, miss, fuzzy_score_get(scores, 0, w, miss) - penalty)
		fuzzy_score_set(scores, 0, w + 1, match, awful_score)
	}

	for p := 1; p < pattern_count; p += 1 {
		for w := 0; w < p; w += 1 {
			fuzzy_score_set(scores, p, w, miss, awful_score)
			fuzzy_score_set(scores, p, w, match, awful_score)
		}
	}

	// The original zeroed this row; the last pattern row reads these cells.
	for w := 0; w < pattern_count; w += 1 {
		fuzzy_score_set(scores, pattern_count, w, miss, 0)
		fuzzy_score_set(scores, pattern_count, w, match, 0)
	}

	for p := 0; p < pattern_count; p += 1 {
		for w := p; w < word_count; w += 1 {
			match_miss_score := fuzzy_score_get(scores, p + 1, w, match)
			miss_miss_score := fuzzy_score_get(scores, p + 1, w, miss)

			if p < pattern_count - 1 {
				match_miss_score -= fuzzy_skip_penalty(matcher, w)
				miss_miss_score -= fuzzy_skip_penalty(matcher, w)
			}

			if match_miss_score > miss_miss_score {
				fuzzy_score_set(scores, p + 1, w + 1, miss, match_miss_score)
			} else {
				fuzzy_score_set(scores, p + 1, w + 1, miss, miss_miss_score)
			}

			match_match_score := awful_score
			if fuzzy_allow_match(matcher, p, w, match) {
				match_match_score = fuzzy_score_get(scores, p, w, match) + fuzzy_match_bonus(matcher, p, w, match)
			}

			miss_match_score := awful_score
			if fuzzy_allow_match(matcher, p, w, miss) {
				miss_match_score = fuzzy_score_get(scores, p, w, miss) + fuzzy_match_bonus(matcher, p, w, miss)
			}

			if match_match_score > miss_match_score {
				fuzzy_score_set(scores, p + 1, w + 1, match, match_match_score)
			} else {
				fuzzy_score_set(scores, p + 1, w + 1, match, miss_match_score)
			}
		}
	}
}

fuzzy_match_bonus :: proc(matcher: ^FuzzyMatcher, p: int, w: int, last: int) -> int {
	s := 1

	// Bonus: case matches, or a Head in the pattern aligns with one in the word.
	// Single-case patterns lack segmentation signals and we assume any character
	// can be a head of a segment.
	if matcher.pattern[p] == matcher.word[w] ||
	   (matcher.word_role[w] == FuzzyCharRole.Head &&
			   (matcher.pattern_single_case || matcher.pattern_role[p] == FuzzyCharRole.Head)) {
		s += 1
	}

	// Bonus: a consecutive match. First character match also gets a bonus to
	// ensure prefix final match score normalizes to 1.0.
	if w == 0 || last == match {
		s += 2
	}

	// Penalty: matching inside a segment (and previous char wasn't matched).
	if matcher.word_role[w] == FuzzyCharRole.Tail && p > 0 && last == miss {
		s -= 3
	}

	// Penalty: a Head in the pattern matches in the middle of a word segment.
	if matcher.pattern_role[p] == FuzzyCharRole.Head && matcher.word_role[w] == FuzzyCharRole.Tail {
		s -= 1
	}

	// Penalty: matching the first pattern character in the middle of a segment.
	if p == 0 && matcher.word_role[w] == FuzzyCharRole.Tail {
		s -= 4
	}

	return s
}

fuzzy_allow_match :: proc(matcher: ^FuzzyMatcher, p: int, w: int, last: int) -> bool {
	if matcher.lower_pattern[p] != matcher.lower_word[w] {
		return false
	}

	if last == miss {

		if matcher.word_role[w] == FuzzyCharRole.Tail &&
		   (matcher.word[w] == matcher.lower_word[w] ||
				   0 >= (cast(uint)matcher.word_type_set & 1 << cast(uint)FuzzyCharType.Lower)) {
			return false
		}
	}

	return true
}
