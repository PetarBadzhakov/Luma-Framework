#pragma once

// Temporary diagnostics for one bug report (NFS 2016 on NVIDIA: the game closes right after its window shows).
// Development builds only: every line starts with "Trace:", and the log's own prefix names the thread.
// Outside Development builds every function is an empty stub.

#include <Windows.h>

#include <dxgi1_2.h>
#include <psapi.h>

#include <atomic>
#include <cstdint>
#include <format>
#include <string>

#include "log.hpp"

namespace Luma::Utils::DevTrace
{
#if DEVELOPMENT && defined(_WIN64)
namespace Detail
{
   inline std::atomic<int> crash_lines = 0;
   inline std::atomic<int> cpp_throw_lines = 0;
   inline void* exception_handler = nullptr;
   inline thread_local bool in_exception_handler = false;

   // The module containing an address and its base, without the loader lock (safe in a crash handler)
   inline void* FindBase(const void* address)
   {
      void* base = nullptr;
      RtlPcToFileHeader(const_cast<void*>(address), &base);
      return base;
   }

   inline std::string ModuleName(void* base)
   {
      // psapi reads the loader's list without taking its lock
      wchar_t name[MAX_PATH] = {};
      if (!K32GetModuleBaseNameW(GetCurrentProcess(), static_cast<HMODULE>(base), name, MAX_PATH))
         return "?";
      char name_utf8[MAX_PATH * 3] = {};
      WideCharToMultiByte(CP_UTF8, 0, name, -1, name_utf8, sizeof(name_utf8), nullptr, nullptr);
      return name_utf8;
   }

   // Return addresses from a faulting context, by the unwind data (x64). No C++ objects, so it can use __try.
   inline USHORT UnwindFrames(CONTEXT* context, void** frames, USHORT max_count)
   {
      USHORT count = 0;
      __try
      {
         while (count < max_count && context->Rip)
         {
            frames[count++] = reinterpret_cast<void*>(context->Rip);
            DWORD64 image_base = 0;
            PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(context->Rip, &image_base, nullptr);
            if (!function)
            {
               // A leaf function: the return address is on top of the stack
               context->Rip = *reinterpret_cast<DWORD64*>(context->Rsp);
               context->Rsp += 8;
               continue;
            }
            void* handler_data = nullptr;
            DWORD64 establisher_frame = 0;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, image_base, context->Rip, function, context, &handler_data, &establisher_frame, nullptr);
         }
      }
      __except (EXCEPTION_EXECUTE_HANDLER)
      {
      }
      return count;
   }

   // The decorated type name of a thrown C++ object (".?AV..."), from the MSVC throw info (x64: RVAs from the thrower's image)
   inline const char* CppThrowTypeName(const EXCEPTION_RECORD* record)
   {
      if (record->NumberParameters < 4)
         return "?";
      __try
      {
         const auto image_base = static_cast<uintptr_t>(record->ExceptionInformation[3]);
         const auto* throw_info = reinterpret_cast<const int32_t*>(record->ExceptionInformation[2]);
         if (!throw_info || !image_base)
            return "?";
         // ThrowInfo: attributes, pmfnUnwind, pForwardCompat, pCatchableTypeArray
         const auto* catchable_types = reinterpret_cast<const int32_t*>(image_base + throw_info[3]);
         // CatchableTypeArray: count, then the CatchableType RVAs; CatchableType: properties, pType
         const auto* first_type = reinterpret_cast<const int32_t*>(image_base + catchable_types[1]);
         // TypeDescriptor: vtable pointer, spare, then the name
         return reinterpret_cast<const char*>(image_base + first_type[1] + 2 * sizeof(void*));
      }
      __except (EXCEPTION_EXECUTE_HANDLER)
      {
         return "?";
      }
   }

   inline bool IsCrashCode(DWORD code)
   {
      switch (code)
      {
      case EXCEPTION_ACCESS_VIOLATION:
      case EXCEPTION_ILLEGAL_INSTRUCTION:
      case EXCEPTION_PRIV_INSTRUCTION:
      case EXCEPTION_INT_DIVIDE_BY_ZERO:
      case EXCEPTION_STACK_OVERFLOW:
      case EXCEPTION_IN_PAGE_ERROR:
      case 0xC0000374: // Heap corruption
      case 0xC0000409: // Stack buffer overrun, fail fast
         return true;
      default:
         return false;
      }
   }
} // namespace Detail

// "module+0xoffset"
inline std::string Where(const void* address)
{
   void* base = Detail::FindBase(address);
   if (!base)
      return std::format("{}", address);
   return std::format("{}+{:#x}", Detail::ModuleName(base), reinterpret_cast<uintptr_t>(address) - reinterpret_cast<uintptr_t>(base));
}

// Who called, most recent first: one entry per run of frames in the same module
inline std::string Callers()
{
   void* frames[48] = {};
   const USHORT count = CaptureStackBackTrace(1, 48, frames, nullptr);
   std::string text;
   void* last_base = nullptr;
   int modules = 0;
   for (USHORT i = 0; i < count && modules < 12; i++)
   {
      void* base = Detail::FindBase(frames[i]);
      if (base && base == last_base)
         continue;
      last_base = base;
      if (!text.empty())
         text += " < ";
      text += Where(frames[i]);
      modules++;
   }
   return text;
}

inline std::string Adapter(IDXGIAdapter* adapter)
{
   if (!adapter)
      return "default";
   DXGI_ADAPTER_DESC desc = {};
   if (FAILED(adapter->GetDesc(&desc)))
      return "?";
   return std::format("vendor {:#06x} device {:#06x}", desc.VendorId, desc.DeviceId);
}

inline const void* Deref(void* const* pointer)
{
   if (!pointer)
      return nullptr;
   return *pointer;
}

inline std::string SwapChainDesc(const DXGI_SWAP_CHAIN_DESC* desc)
{
   if (!desc)
      return "no desc";
   return std::format("{}x{} format {} buffers {} windowed {} swap effect {} flags {:#x} window {}", desc->BufferDesc.Width, desc->BufferDesc.Height, int(desc->BufferDesc.Format),
      desc->BufferCount, desc->Windowed, int(desc->SwapEffect), desc->Flags, static_cast<const void*>(desc->OutputWindow));
}

inline std::string SwapChainDesc1(const DXGI_SWAP_CHAIN_DESC1* desc)
{
   if (!desc)
      return "no desc";
   return std::format("{}x{} format {} buffers {} swap effect {} flags {:#x}", desc->Width, desc->Height, int(desc->Format), desc->BufferCount, int(desc->SwapEffect), desc->Flags);
}

// The first bytes of a function, to see whether something already hooked it (a jump: E9, FF 25, 48 B8 .. FF E0)
inline std::string FirstBytes(const void* function)
{
   if (!function)
      return "null";
   std::string text;
   const auto* bytes = static_cast<const uint8_t*>(function);
   for (int i = 0; i < 12; i++)
      text += std::format("{:02x}", bytes[i]);
   return text;
}

template <typename... Args>
void Line(std::format_string<Args...> format, Args&&... args)
{
   Log::Write(Log::Level::Info, "Trace: " + std::format(format, std::forward<Args>(args)...));
}

// True for the first `limit` calls with this counter
inline bool Allow(std::atomic<int>& counter, int limit)
{
   return counter.fetch_add(1) < limit;
}

// A new stage of startup: the crash log budget starts over, so early noise (DRM, the drivers) can't use it up
inline void Phase(const char* name)
{
   Detail::crash_lines = 0;
   Detail::cpp_throw_lines = 0;
   Line("phase: {}", name);
}

inline LONG CALLBACK OnException(EXCEPTION_POINTERS* info)
{
   const DWORD code = info->ExceptionRecord->ExceptionCode;
   const bool is_cpp_throw = code == 0xE06D7363;
   if (Detail::in_exception_handler || (!is_cpp_throw && !Detail::IsCrashCode(code)))
      return EXCEPTION_CONTINUE_SEARCH;
   if (is_cpp_throw && !Allow(Detail::cpp_throw_lines, 16))
      return EXCEPTION_CONTINUE_SEARCH;
   if (!is_cpp_throw && !Allow(Detail::crash_lines, 32))
      return EXCEPTION_CONTINUE_SEARCH;
   Detail::in_exception_handler = true;
   std::string text = std::format("Trace: exception {:#010x} at {}", code, Where(info->ExceptionRecord->ExceptionAddress));
   if (code == EXCEPTION_ACCESS_VIOLATION && info->ExceptionRecord->NumberParameters >= 2)
      text += std::format(" ({} {:#x})", info->ExceptionRecord->ExceptionInformation[0] == 0 ? "reading" : (info->ExceptionRecord->ExceptionInformation[0] == 1 ? "writing" : "executing"),
         info->ExceptionRecord->ExceptionInformation[1]);
   if (is_cpp_throw)
      text += std::format(" (C++ throw of {})", Detail::CppThrowTypeName(info->ExceptionRecord));
   if (code != EXCEPTION_STACK_OVERFLOW)
   {
      CONTEXT context = *info->ContextRecord;
      void* frames[28] = {};
      const USHORT count = Detail::UnwindFrames(&context, frames, 28);
      text += ", stack:";
      for (USHORT i = 0; i < count; i++)
         text += " " + Where(frames[i]);
   }
   Log::Write(Log::Level::Warning, text);
   Detail::in_exception_handler = false;
   return EXCEPTION_CONTINUE_SEARCH;
}

// First in line: it only logs, then lets the game's own handlers (and its crash dump) do as before
inline void InstallCrashTrace()
{
   Detail::exception_handler = AddVectoredExceptionHandler(1, &OnException);
   Line("crash trace installed: {}", Detail::exception_handler != nullptr);
}

inline void RemoveCrashTrace()
{
   if (Detail::exception_handler)
      RemoveVectoredExceptionHandler(Detail::exception_handler);
   Detail::exception_handler = nullptr;
}
#else
inline std::string Where(const void*)
{
   return {};
}
inline std::string Callers()
{
   return {};
}
inline std::string Adapter(IDXGIAdapter*)
{
   return {};
}
inline const void* Deref(void* const*)
{
   return nullptr;
}
inline std::string SwapChainDesc(const DXGI_SWAP_CHAIN_DESC*)
{
   return {};
}
inline std::string SwapChainDesc1(const DXGI_SWAP_CHAIN_DESC1*)
{
   return {};
}
inline std::string FirstBytes(const void*)
{
   return {};
}
template <typename... Args>
void Line(std::format_string<Args...>, Args&&...)
{
}
inline bool Allow(std::atomic<int>&, int)
{
   return false;
}
inline void Phase(const char*)
{
}
inline void InstallCrashTrace()
{
}
inline void RemoveCrashTrace()
{
}
#endif
} // namespace Luma::Utils::DevTrace
