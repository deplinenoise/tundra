#include "IncludeScanner.hpp"
#include "DagData.hpp"
#include "MemAllocLinear.hpp"
#include "MemAllocHeap.hpp"
#include "TestHarness.hpp"
#include <string.h>

using namespace t2;

class IncludeScannerTest : public ::testing::Test
{
protected:
  MemAllocHeap heap;
  MemAllocLinear alloc;

protected:
  void SetUp() override
  {
    HeapInit(&heap);
    LinearAllocInit(&alloc, &heap, 10 * 1024 * 1024, "Test Allocator");
  }

  void TearDown() override
  {
    LinearAllocDestroy(&alloc);
    HeapDestroy(&heap);
  }

};


TEST_F(IncludeScannerTest, EmptyFile)
{
  char data[1] = { '\0' };
  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_EQ(nullptr, incs);
}

TEST_F(IncludeScannerTest, SingleIncludeNewline)
{
  char data[] = "#include \"foo.h\"\n";
  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_NE(nullptr, incs);

  ASSERT_STREQ("foo.h", incs->m_String);
  ASSERT_EQ(5, incs->m_StringLen);
  ASSERT_EQ(false, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_EQ(nullptr, incs->m_Next);
}

TEST_F(IncludeScannerTest, NoClosingTerminator)
{
  char data[] = "#include <bar.h\n";
  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_EQ(nullptr, incs);
}

TEST_F(IncludeScannerTest, SingleIncludeNoNewLine)
{
  char data[] = "#include <bar.h>";

  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_NE(nullptr, data);

  ASSERT_STREQ("bar.h", incs->m_String);
  ASSERT_EQ(5, incs->m_StringLen);
  ASSERT_EQ(true, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_EQ(nullptr, incs->m_Next);
}

TEST_F(IncludeScannerTest, MaxWhitespace)
{
  char data[] = "\n\n   #      include     <bar.h>  \n\n";

  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_NE(nullptr, data);

  ASSERT_STREQ("bar.h", incs->m_String);
  ASSERT_EQ(5, incs->m_StringLen);
  ASSERT_EQ(true, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_EQ(nullptr, incs->m_Next);
}

TEST_F(IncludeScannerTest, MultiIncludes)
{
  char data[] =
    "#include <foo.h>\n"
    "#include \"a.h\"\n"
    "#include <foo/bar/baz.h>\n";

  IncludeData* incs = ScanIncludesCpp(data, &alloc);
  ASSERT_NE(nullptr, data);

  ASSERT_STREQ("foo.h", incs->m_String);
  ASSERT_EQ(5, incs->m_StringLen);
  ASSERT_EQ(true, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_NE(nullptr, incs->m_Next);

  incs = incs->m_Next;

  ASSERT_STREQ("a.h", incs->m_String);
  ASSERT_EQ(3, incs->m_StringLen);
  ASSERT_EQ(false, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_NE(nullptr, incs->m_Next);

  incs = incs->m_Next;

  ASSERT_STREQ("foo/bar/baz.h", incs->m_String);
  ASSERT_EQ(13, incs->m_StringLen);
  ASSERT_EQ(true, incs->m_IsSystemInclude);
  ASSERT_EQ(true, incs->m_ShouldFollow);
  ASSERT_EQ(nullptr, incs->m_Next);
}

struct KeywordSpec
{
  const char* m_Text;
  bool        m_ShouldFollow;
};

// Build an in-memory GenericScannerData with valid FrozenPtr relative offsets.
static const GenericScannerData* MakeGenericScanner(
    MemAllocLinear* alloc,
    uint32_t flags,
    const KeywordSpec* kws,
    size_t kw_count)
{
  uint8_t* header_raw = (uint8_t*) LinearAllocate(alloc, sizeof(GenericScannerData), 8);
  memset(header_raw, 0, sizeof(GenericScannerData));
  GenericScannerData* cfg = reinterpret_cast<GenericScannerData*>(header_raw);

  uint8_t* kw_raw = nullptr;
  if (kw_count > 0)
  {
    kw_raw = (uint8_t*) LinearAllocate(alloc, sizeof(KeywordData) * kw_count, 4);
    memset(kw_raw, 0, sizeof(KeywordData) * kw_count);
  }

  int32_t scanner_type = ScannerType::kGeneric;
  memcpy(&cfg->m_ScannerType, &scanner_type, sizeof(scanner_type));
  cfg->m_Flags = flags;

  int32_t count_i32 = (int32_t) kw_count;
  uint8_t* kw_array_field = reinterpret_cast<uint8_t*>(&cfg->m_Keywords);
  memcpy(kw_array_field, &count_i32, sizeof(count_i32));
  if (kw_count > 0)
  {
    uint8_t* ptr_field = kw_array_field + sizeof(int32_t);
    int32_t rel = (int32_t) (kw_raw - ptr_field);
    memcpy(ptr_field, &rel, sizeof(rel));
  }

  for (size_t i = 0; i < kw_count; ++i)
  {
    size_t len = strlen(kws[i].m_Text);
    uint8_t* str_copy = (uint8_t*) LinearAllocate(alloc, len + 1, 1);
    memcpy(str_copy, kws[i].m_Text, len + 1);

    KeywordData* entry = reinterpret_cast<KeywordData*>(kw_raw + i * sizeof(KeywordData));
    uint8_t* str_ptr_field = reinterpret_cast<uint8_t*>(&entry->m_String);
    int32_t rel = (int32_t) (str_copy - str_ptr_field);
    memcpy(str_ptr_field, &rel, sizeof(rel));

    entry->m_StringLength = (int16_t) len;
    entry->m_ShouldFollow = kws[i].m_ShouldFollow ? 1 : 0;
  }

  return cfg;
}

TEST_F(IncludeScannerTest, GenericAsmLabelsBeforeIncbin)
{
  const KeywordSpec kws[] = {
    { "%include", true },
    { "incbin",   false },
    { ".incbin",  false },
  };
  const uint32_t flags =
      GenericScannerData::kFlagRequireWhitespace | GenericScannerData::kFlagUseSeparators;
  const GenericScannerData* cfg = MakeGenericScanner(&alloc, flags, kws, ARRAY_SIZE(kws));

  char data[] =
    "label:  incbin \"one.bin\"\n"
    "label2:incbin \"two.bin\"\n"
    "global_lbl:: incbin \"three.bin\"\n"
    "global_nospace::incbin \"three_b.bin\"\n"
    "  .local_1:\tincbin \"four.bin\"\n"
    "1: .incbin \"five.bin\"\n"
    "col0_nocolon incbin \"six.bin\"\n"
    "incbin: incbin \"seven.bin\"\n"
    "incbin_data: incbin \"eight.bin\"\n"
    "lbl_inc: %include \"nine.i\"\n"
    "spaced_colon : incbin \"ten.bin\"\r\n"
    "a: b: .incbin \"eleven.bin\"\n"
    "..@123.foo: incbin \"twelve.bin\"\n"
    "1$: incbin \"thirteen.bin\"\n"
    "?lbl: incbin \"fourteen.bin\"\n"
    "incbin incbin \"fifteen.bin\"";

  IncludeData* incs = ScanIncludesGeneric(data, &alloc, *cfg);

  const char* expected[] = {
    "one.bin", "two.bin", "three.bin", "three_b.bin", "four.bin",
    "five.bin", "six.bin", "seven.bin", "eight.bin", "nine.i",
    "ten.bin", "eleven.bin", "twelve.bin", "thirteen.bin", "fourteen.bin",
    "fifteen.bin",
  };
  const bool expected_follow[] = {
    false, false, false, false, false,
    false, false, false, false, true,
    false, false, false, false, false,
    false,
  };

  for (size_t i = 0; i < ARRAY_SIZE(expected); ++i)
  {
    ASSERT_NE(nullptr, incs) << "missing item " << i;
    ASSERT_STREQ(expected[i], incs->m_String);
    ASSERT_EQ(strlen(expected[i]), incs->m_StringLen);
    ASSERT_EQ(expected_follow[i], incs->m_ShouldFollow);
    incs = incs->m_Next;
  }
  ASSERT_EQ(nullptr, incs);
}

TEST_F(IncludeScannerTest, GenericAsmRejectsCommentsAndInvalidForms)
{
  const KeywordSpec kws[] = {
    { "",         true },
    { "%include", true },
    { "incbin",   false },
  };
  const uint32_t flags =
      GenericScannerData::kFlagRequireWhitespace | GenericScannerData::kFlagUseSeparators;
  const GenericScannerData* cfg = MakeGenericScanner(&alloc, flags, kws, ARRAY_SIZE(kws));

  char data[] =
    "\n"
    "incbin \"col0_bare.bin\"\n"
    "; incbin \"semicolon_comment.bin\"\n"
    "; label: incbin \"semicolon_label.bin\"\n"
    "# incbin \"hash_comment.bin\"\n"
    "* incbin \"star_comment.bin\"\n"
    "@ incbin \"arm_at_comment.bin\"\n"
    "@foo: incbin \"arm_at_label_comment.bin\"\n"
    "// incbin \"slash_comment.bin\"\n"
    "/* incbin \"c_comment.bin\" */\n"
    "  foo incbin \"indented_non_label.bin\"\n"
    "label::: incbin \"triple_colon.bin\"\n"
    ": incbin \"bare_colon.bin\"\n"
    ":: incbin \"bare_double_colon.bin\"\n"
    "incbin: db 0\n"
    "label:\r\n"
    "label::\n"
    "label: incbin\r\n"
    "\xc3\xa5: incbin \"non_ascii_label.bin\"\n"
    "label: incbin";

  IncludeData* incs = ScanIncludesGeneric(data, &alloc, *cfg);
  ASSERT_EQ(nullptr, incs);
}

TEST_F(IncludeScannerTest, GenericBarePathsWithLabels)
{
  const KeywordSpec kws[] = {
    { "incbin", false },
  };
  const uint32_t flags = GenericScannerData::kFlagRequireWhitespace;
  const GenericScannerData* cfg = MakeGenericScanner(&alloc, flags, kws, ARRAY_SIZE(kws));

  char data[] =
    "label: incbin bare_lf.bin\n"
    "label2: incbin bare_crlf.bin\r\n"
    "1$ incbin bare_col0.bin";

  IncludeData* incs = ScanIncludesGeneric(data, &alloc, *cfg);
  const char* expected[] = { "bare_lf.bin", "bare_crlf.bin", "bare_col0.bin" };
  for (size_t i = 0; i < ARRAY_SIZE(expected); ++i)
  {
    ASSERT_NE(nullptr, incs) << "missing item " << i;
    ASSERT_STREQ(expected[i], incs->m_String);
    ASSERT_EQ(strlen(expected[i]), incs->m_StringLen);
    ASSERT_EQ(false, incs->m_ShouldFollow);
    incs = incs->m_Next;
  }
  ASSERT_EQ(nullptr, incs);
}

TEST_F(IncludeScannerTest, GenericNoRequireWhitespaceAndPrefixKeyword)
{
  const KeywordSpec kws[] = {
    { "inc",    true },
    { "incbin", false },
  };
  const uint32_t flags = GenericScannerData::kFlagUseSeparators;
  const GenericScannerData* cfg = MakeGenericScanner(&alloc, flags, kws, ARRAY_SIZE(kws));

  char data[] =
    "incbin \"bare.bin\"\n"
    "label: incbin \"labeled.bin\"\n"
    "prose incbin \"should_not_match.bin\"\n";

  IncludeData* incs = ScanIncludesGeneric(data, &alloc, *cfg);
  ASSERT_NE(nullptr, incs);
  ASSERT_STREQ("bare.bin", incs->m_String);
  ASSERT_EQ(false, incs->m_ShouldFollow);

  incs = incs->m_Next;
  ASSERT_NE(nullptr, incs);
  ASSERT_STREQ("labeled.bin", incs->m_String);
  ASSERT_EQ(false, incs->m_ShouldFollow);

  ASSERT_EQ(nullptr, incs->m_Next);
}
