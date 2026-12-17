//===--- FramePointerUnwinder.swift ---------------------------*- swift -*-===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2023 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//
//
//  Unwind the stack by chasing the frame pointer.
//
//===----------------------------------------------------------------------===//

import Swift

@_spi(Unwinders)
@available(BacktracingDT 6.2, *)
public struct FramePointerUnwinder<C: Context, M: MemoryReader>: Sequence, IteratorProtocol {
  public typealias Context = C
  public typealias MemoryReader = M
  public typealias Address = Context.Address

  var pc: Address
  var fp: Address
  var asyncContext: Address
  var first: Bool
  var isAsync: Bool
  var done: Bool
  var followAsyncFrames: Bool

  #if os(Linux) || os(Android)
  var images: ImageMap?

  /// The return address of the call to the async function inside
  /// `swift_task_enterAsyncTrampoline()`, or 0 if it is unknown.
  var resumeTrampolineReturnAddress: Address

  /// Whether `pc` is a return address, which is true for all but frame 0.
  var pcIsReturnAddress: Bool
  #endif

  var reader: MemoryReader

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  public init(context: Context,
              images: ImageMap?,
              memoryReader: MemoryReader) {
    self.init(context: context,
              images: images,
              memoryReader: memoryReader,
              followAsyncFrames: true)
  }

  /// If `followAsyncFrames` is false, the unwinder never switches to the
  /// async context chain, so it returns only the frames on the machine stack.
  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  public init(context: Context,
              images: ImageMap?,
              memoryReader: MemoryReader,
              followAsyncFrames: Bool) {

    pc = Address(context.programCounter)
    fp = Address(context.framePointer)
    first = true
    isAsync = false
    done = false
    asyncContext = 0
    reader = memoryReader
    self.followAsyncFrames = followAsyncFrames

    // On Linux, the unwinder needs images in order to spot async frames
    #if os(Linux) || os(Android)
    self.images = images
    resumeTrampolineReturnAddress = 0
    pcIsReturnAddress = false
    #endif
  }

  #if os(Linux) || os(Android)
  /// If `resumeTrampolineReturnAddress` is not 0, it is the return address of
  /// the call to the async function inside
  /// `swift_task_enterAsyncTrampoline()` in the process being unwound, and the
  /// unwinder uses it instead of symbol names to spot async frames.
  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  public init(context: Context,
              images: ImageMap?,
              memoryReader: MemoryReader,
              followAsyncFrames: Bool,
              resumeTrampolineReturnAddress: UInt64) {
    self.init(context: context,
              images: images,
              memoryReader: memoryReader,
              followAsyncFrames: followAsyncFrames)

    let returnAddress = Address(truncatingIfNeeded: resumeTrampolineReturnAddress)
    self.resumeTrampolineReturnAddress = returnAddress

    #if arch(arm64)
    // If frame 0 is an async function without a frame record, the link
    // register still holds the trampoline's return address, and x22 holds
    // the async context.  The link register also holds it in the trampoline
    // just after the call returns, so ignore PCs near the return address.
    let pc0 = stripPtrAuth(pc)
    let distance = pc0 > returnAddress ? pc0 - returnAddress
                                       : returnAddress - pc0
    if followAsyncFrames && returnAddress != 0 && distance >= 64,
       let arm64Context = context as? ARM64Context,
       let lr = arm64Context.getRegister(.x30),
       let x22 = arm64Context.getRegister(.x22),
       stripPtrAuth(Address(truncatingIfNeeded: lr)) == returnAddress {
      // An async function that does have a frame record is handled by
      // isAsyncFrame(), which gets the async context from the frame.
      let savedLR = try? reader.fetch(
        from: MemoryReader.Address(stripPtrAuth(fp)
                                     &+ Address(MemoryLayout<Address>.size)),
        as: Address.self
      )
      if savedLR.map({ stripPtrAuth($0) }) != returnAddress {
        isAsync = true
        asyncContext = Address(truncatingIfNeeded: x22)
      }
    }
    #endif
  }
  #endif

  private func isAsyncSymbol(_ mangledName: String) -> Bool {
    let mangledUTF8 = mangledName.utf8
    if mangledUTF8.last == UInt8(ascii: "_") {
      let withoutUnderscore = mangledUTF8.dropLast(1)
      if let beforeIndexNdx = withoutUnderscore.lastIndex(
           where: { $0 < UInt8(ascii: "0") || $0 > UInt8(ascii: "9") }
         ) {
        let beforeIndex = withoutUnderscore[...beforeIndexNdx]
        let suffix = beforeIndex.suffix(2)
        let awaitResume = "TY".utf8
        let suspendResume = "TQ".utf8
        return suffix.elementsEqual(awaitResume) ||
          suffix.elementsEqual(suspendResume)
      }
    }
    return false
  }

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  private mutating func isAsyncPC(_ pc: Address) -> Bool {
    guard followAsyncFrames else {
      return false
    }

    // On Linux, we need to examine the PC to see if this is an async frame
    #if os(Linux) || os(Android)
    // If we know the trampoline's return address, isAsyncFrame() does this.
    if resumeTrampolineReturnAddress != 0 {
      return false
    }

    // A return address might be just past the end of the calling function.
    let callerPC = pcIsReturnAddress ? pc &- 1 : pc

    guard let address = Backtrace.Address(callerPC) else {
      return false
    }

    if let images = images,
       let imageNdx = images.indexOfImage(at: address) {
      let base = images[imageNdx].baseAddress
      let relativeAddress: ImageSource.Address
      let cache = ElfImageCache.threadLocal

      if let hit = cache.lookup(path: images[imageNdx].path) {
        switch hit {
          case let .elf32Image(image):
            relativeAddress = ImageSource.Address(address - base)
              + image.imageBase
            if let theSymbol = image.lookupSymbol(address: relativeAddress) {
              return isAsyncSymbol(theSymbol.name)
            }
          case let .elf64Image(image):
            relativeAddress = ImageSource.Address(address - base)
              + image.imageBase
            if let theSymbol = image.lookupSymbol(address: relativeAddress) {
              return isAsyncSymbol(theSymbol.name)
            }
        }
      }
    }
    #endif

    return false
  }

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  private func isAsyncFrame(_ storedFp: Address,
                            returnAddress: Address) -> Bool {
    #if os(anyAppleOS) && (arch(arm64) || arch(arm64_32) || arch(x86_64))
    // On Darwin, we borrow a bit of the frame pointer to indicate async
    // stack frames
    return (storedFp & (1 << 60)) != 0
    #elseif os(Linux) || os(Android)
    // The async function that swift_task_enterAsyncTrampoline() called has the
    // trampoline's return address in its frame record
    return followAsyncFrames && resumeTrampolineReturnAddress != 0
      && returnAddress == resumeTrampolineReturnAddress
    #else
    return false
    #endif
  }

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  private func stripPtrAuth(_ address: Address) -> Address {
    return Context.stripPtrAuth(address: address)
  }

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  private mutating func fetchAsyncContext() -> Bool {
    let strippedFp = stripPtrAuth(fp)

    do {
      asyncContext = try reader.fetch(from: MemoryReader.Address(strippedFp - 8),
                                      as: Address.self)
      return true
    } catch {
      return false
    }
  }

  @_specialize(exported: true, kind: full, where C == HostContext, M == UnsafeLocalMemoryReader)
  #if os(macOS) || os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == RemoteMemoryReader)
  #endif
  #if os(Linux) || os(Android)
  @_specialize(exported: true, kind: full, where C == HostContext, M == MemserverMemoryReader)
  #endif
  public mutating func next() -> RichFrame<Address>? {
    if done {
      return nil
    }

    if first {
      first = false
      pc = stripPtrAuth(pc)
      return .programCounter(pc)
    }

    if !isAsync {
      if !isAsyncPC(pc) {
        // Try to read the next fp/pc pair
        var next: Address = 0
        let strippedFp = stripPtrAuth(fp)

        if strippedFp == 0
             || !Context.isAlignedForStack(framePointer:strippedFp) {
          done = true
          return nil
        }

        do {
          pc = stripPtrAuth(try reader.fetch(
                              from:MemoryReader.Address(
                                strippedFp
                                  + Address(MemoryLayout<Address>.size)
                              ),
                              as: Address.self))
          next = try reader.fetch(from: MemoryReader.Address(strippedFp),
                                  as: Address.self)
        } catch {
          done = true
          return nil
        }

        #if os(anyAppleOS) && (arch(arm64) || arch(arm64_32) || arch(x86_64))
        // Clear the async frame flag so that we carry on walking the
        // machine stack instead.
        if !followAsyncFrames {
          next &= ~(1 << 60)
        }
        #endif

        let strippedNext = stripPtrAuth(next)
        if strippedNext <= strippedFp || pc == 0 {
          done = true
          return nil
        }

        if !isAsyncFrame(next, returnAddress: pc) {
          fp = next
          #if os(Linux) || os(Android)
          pcIsReturnAddress = true
          #endif
          return .returnAddress(pc)
        }
      }

      isAsync = true
      if !fetchAsyncContext() {
        done = true
        return nil
      }
    }

    // If we get here, we're in async mode

    var next: Address = 0
    let strippedCtx = stripPtrAuth(asyncContext)

    if strippedCtx == 0 {
      done = true
      return nil
    }

    #if arch(arm64_32)

    // On arm64_32, the two pointers at the start of the context are 32-bit,
    // although the stack layout is identical to vanilla arm64
    do {
      var next32 = try reader.fetch(from: MemoryReader.Address(strippedCtx),
                                    as: UInt32.self)
      var pc32 = try reader.fetch(from: MemoryReader.Address(strippedCtx + 4),
                                  as: UInt32.self)

      next = Address(next32)
      pc = stripPtrAuth(Address(pc32))
    } catch {
      done = true
      return nil
    }
    #else

    // Otherwise it's two 64-bit words
    do {
      next = try reader.fetch(from: MemoryReader.Address(strippedCtx),
                              as: Address.self)
      pc = stripPtrAuth(try reader.fetch(from: MemoryReader.Address(strippedCtx + 8),
                                         as: Address.self))
    } catch {
      done = true
      return nil
    }

    #endif

    asyncContext = next
    return .asyncResumePoint(pc)
  }
}
