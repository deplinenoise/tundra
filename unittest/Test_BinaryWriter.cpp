#include "BinaryWriter.hpp"
#include "MemAllocHeap.hpp"
#include "TestHarness.hpp"

#include <stdio.h>
#include <string>
#include <vector>

using namespace t2;

class BinaryWriterTest : public ::testing::Test
{
protected:
  MemAllocHeap heap;
  std::string  filename;

protected:
  void SetUp() override
  {
    HeapInit(&heap);
    filename = std::string(::testing::TempDir()) + "t2-binarywriter-test.bin";
  }

  void TearDown() override
  {
    remove(filename.c_str());
    HeapDestroy(&heap);
  }

  bool WriteSample()
  {
    BinaryWriter writer;
    BinaryWriterInit(&writer, &heap);
    BinarySegment* main_seg = BinaryWriterAddSegment(&writer);
    BinarySegment* str_seg  = BinaryWriterAddSegment(&writer);
    BinarySegmentWriteUint32(main_seg, 0x12345678);
    BinarySegmentWritePointer(main_seg, BinarySegmentPosition(str_seg));
    BinarySegmentWriteStringData(str_seg, "hello");
    bool result = BinaryWriterFlush(&writer, filename.c_str());
    BinaryWriterDestroy(&writer);
    return result;
  }

  std::vector<char> ReadBack()
  {
    std::vector<char> data;
    FILE* f = fopen(filename.c_str(), "rb");
    if (!f)
      return data;
    char buf[4096];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0)
      data.insert(data.end(), buf, buf + n);
    fclose(f);
    return data;
  }
};

TEST_F(BinaryWriterTest, WrittenFileIsComplete)
{
  ASSERT_TRUE(WriteSample());
  std::vector<char> data = ReadBack();
  ASSERT_GT(data.size(), sizeof(BinaryFileTrailer));
  ASSERT_TRUE(BinaryFileIsComplete(data.data(), data.size()));
}

TEST_F(BinaryWriterTest, TruncatedFileIsIncomplete)
{
  ASSERT_TRUE(WriteSample());
  std::vector<char> data = ReadBack();

  for (size_t size = 0; size < data.size(); ++size)
  {
    ASSERT_FALSE(BinaryFileIsComplete(data.data(), size)) << "size " << size;
  }
}

TEST_F(BinaryWriterTest, ExtendedFileIsIncomplete)
{
  ASSERT_TRUE(WriteSample());
  std::vector<char> data = ReadBack();
  data.resize(data.size() + 16, 0);
  ASSERT_FALSE(BinaryFileIsComplete(data.data(), data.size()));
}

TEST_F(BinaryWriterTest, FailedWriteReportsFailure)
{
  filename = std::string(::testing::TempDir()) + "no-such-dir/t2-binarywriter-test.bin";
  ASSERT_FALSE(WriteSample());
}
