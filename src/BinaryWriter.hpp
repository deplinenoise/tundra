#ifndef BINARYWRITER_HPP
#define BINARYWRITER_HPP

#include "Buffer.hpp"

namespace t2
{

struct MemAllocHeap;
struct BinarySegment;

struct BinaryLocator
{
  int32_t m_SegIndex;
  size_t  m_Offset;
};

struct BinaryFixup
{
  size_t        m_PointerOffset;   // Offset to pointer in segment with fixup.
  BinaryLocator m_Target;          // What the pointer points to.
};

struct BinaryWriter
{
  MemAllocHeap*          m_Heap;
  Buffer<BinarySegment*> m_Segments;
};

size_t BinarySegmentSize(BinarySegment* seg);

void BinarySegmentAlign(BinarySegment* seg, size_t alignment);

void* BinarySegmentAlloc(BinarySegment* seg, size_t len);
void BinarySegmentWrite(BinarySegment* seg, const void* data, size_t len);
void BinarySegmentWritePointer(BinarySegment* seg, BinaryLocator locator);

inline void BinarySegmentWriteUint8(BinarySegment* seg, uint8_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteInt16(BinarySegment* seg, int16_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteInt32(BinarySegment* seg, int32_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteInt64(BinarySegment* seg, int64_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteUint32(BinarySegment* seg, uint32_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteUint64(BinarySegment* seg, uint64_t v)
{
  BinarySegmentWrite(seg, &v, sizeof v);
}

inline void BinarySegmentWriteStringData(BinarySegment* seg, const char* s)
{
  BinarySegmentWrite(seg, s, strlen(s) + 1); // include the nul terminator
}

inline void BinarySegmentWriteNullPointer(BinarySegment* seg)
{
  BinarySegmentWriteUint32(seg, 0);
}

BinaryLocator BinarySegmentPosition(BinarySegment *seg);

void BinaryWriterInit(BinaryWriter* w, MemAllocHeap* heap);
void BinaryWriterDestroy(BinaryWriter* w);

BinarySegment* BinaryWriterAddSegment(BinaryWriter* w);

// Writes all segments to out_fn, followed by a BinaryFileTrailer. Returns
// false (and removes out_fn) if any part of the write fails. Callers should
// write to a temporary file and rename it into place on success.
bool BinaryWriterFlush(BinaryWriter* w, const char* out_fn);

// Every file written by BinaryWriterFlush() ends with this trailer. A reader
// uses it to tell a complete file from one that is cut short or has extra
// data, as a full disk or an interrupted write can leave; such a file would
// otherwise look valid, since its header comes first. Files aren't synced to
// disk, so after a power loss a file can also be the right size with some of
// its contents missing (zeroed); the trailer doesn't detect that.
//
// Readers check a file's own magic number before the trailer, so that files
// from other versions (such as ones written before the trailer was added,
// which is why the magic numbers were bumped then) are dropped without a
// warning.
struct BinaryFileTrailer
{
  enum { MagicNumber = 0x74326e64 }; // 't2nd'

  uint32_t m_MagicNumber;
  uint32_t m_Reserved;
  uint64_t m_FileSize;     // Size of the whole file, trailer included.
};
static_assert(sizeof(BinaryFileTrailer) == 16, "struct layout");

// True if the size bytes at data are a complete file written by
// BinaryWriterFlush().
bool BinaryFileIsComplete(const void* data, size_t size);

}

#endif
