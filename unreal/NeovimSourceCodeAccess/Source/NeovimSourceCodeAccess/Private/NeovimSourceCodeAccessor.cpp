#include "NeovimSourceCodeAccessor.h"

#include "HAL/PlatformMisc.h"
#include "HAL/PlatformProcess.h"
#include "Misc/Paths.h"

// Unreal's wrapper, not <Windows.h>: it undefines macros like GetEnvironmentVariable that would rename FPlatformMisc calls
#include "Windows/WindowsHWrapper.h"

DEFINE_LOG_CATEGORY_STATIC(LogNeovimSourceCodeAccess, Log, All);

#define LOCTEXT_NAMESPACE "NeovimSourceCodeAccessor"

namespace
{
	// must match UNREAL_PIPE in lua/config/unreal.lua
	const TCHAR* GNeovimPipe = TEXT("\\\\.\\pipe\\nvim-unreal");

	FString FindOnPath(const TCHAR* Exe)
	{
		TArray<FString> Dirs;
		FPlatformMisc::GetEnvironmentVariable(TEXT("PATH")).ParseIntoArray(Dirs, TEXT(";"), true);
		for (FString& Dir : Dirs)
		{
			Dir.ReplaceInline(TEXT("\""), TEXT(""));
			Dir.TrimStartAndEndInline();
			const FString Candidate = FPaths::Combine(Dir, Exe);
			if (!Dir.IsEmpty() && FPaths::FileExists(Candidate))
			{
				return Candidate;
			}
		}
		return FString();
	}

	FString ProjectRoot()
	{
		FString Dir = FPaths::ConvertRelativePathToFull(FPaths::ProjectDir());
		Dir.RemoveFromEnd(TEXT("/"));
		return Dir;
	}

	// WaitNamedPipe answers "does this pipe exist" without taking one of the server's connections
	bool IsNeovimListening()
	{
		if (::WaitNamedPipeW(GNeovimPipe, 1))
		{
			return true;
		}
		// busy (every instance connected) still means Neovim is there
		return ::GetLastError() != ERROR_FILE_NOT_FOUND;
	}
}

void FNeovimSourceCodeAccessor::RefreshAvailability()
{
	NvimPath = FindOnPath(TEXT("nvim.exe"));
	if (NvimPath.IsEmpty())
	{
		const FString Default = TEXT("C:/Program Files/Neovim/bin/nvim.exe");
		if (FPaths::FileExists(Default))
		{
			NvimPath = Default;
		}
	}
	TerminalPath = FindOnPath(TEXT("wt.exe"));

	UE_LOG(LogNeovimSourceCodeAccess, Log, TEXT("nvim: '%s', wt: '%s'"), *NvimPath, *TerminalPath);
}

bool FNeovimSourceCodeAccessor::CanAccessSourceCode() const
{
	return !NvimPath.IsEmpty();
}

FName FNeovimSourceCodeAccessor::GetFName() const
{
	return FName("Neovim");
}

FText FNeovimSourceCodeAccessor::GetNameText() const
{
	return LOCTEXT("NeovimDisplayName", "Neovim");
}

FText FNeovimSourceCodeAccessor::GetDescriptionText() const
{
	return LOCTEXT("NeovimDisplayDesc", "Open source code files in Neovim");
}

bool FNeovimSourceCodeAccessor::OpenSolution()
{
	return Open(ProjectRoot(), 0, 0);
}

bool FNeovimSourceCodeAccessor::OpenSolutionAtPath(const FString& InSolutionPath)
{
	return Open(ProjectRoot(), 0, 0);
}

bool FNeovimSourceCodeAccessor::DoesSolutionExist() const
{
	return true;
}

bool FNeovimSourceCodeAccessor::OpenFileAtLine(const FString& FullPath, int32 LineNumber, int32 ColumnNumber)
{
	return Open(FullPath, LineNumber, ColumnNumber);
}

bool FNeovimSourceCodeAccessor::OpenSourceFiles(const TArray<FString>& AbsoluteSourcePaths)
{
	bool bAllOpened = true;
	for (const FString& Path : AbsoluteSourcePaths)
	{
		bAllOpened &= Open(Path, 0, 0);
	}
	return bAllOpened;
}

bool FNeovimSourceCodeAccessor::AddSourceFiles(const TArray<FString>& AbsoluteSourcePaths, const TArray<FString>& AvailableModules)
{
	return true;
}

bool FNeovimSourceCodeAccessor::SaveAllOpenDocuments() const
{
	return true;
}

void FNeovimSourceCodeAccessor::Tick(const float DeltaTime)
{
}

bool FNeovimSourceCodeAccessor::Open(const FString& InPath, int32 Line, int32 Column)
{
	if (!CanAccessSourceCode())
	{
		RefreshAvailability();
		if (!CanAccessSourceCode())
		{
			UE_LOG(LogNeovimSourceCodeAccess, Warning, TEXT("nvim.exe not found on PATH"));
			return false;
		}
	}

	FString Path = FPaths::ConvertRelativePathToFull(InPath);
	FPaths::NormalizeFilename(Path);

	return IsNeovimListening()
		? SendToRunningNeovim(Path, Line, Column)
		: LaunchNeovim(Path, Line, Column);
}

bool FNeovimSourceCodeAccessor::SendToRunningNeovim(const FString& Path, int32 Line, int32 Column)
{
	// the path sits in a Vim single-quoted string, where '' is a literal quote
	const FString Quoted = Path.Replace(TEXT("'"), TEXT("''"));
	const FString Args = FString::Printf(
		TEXT("--server %s --remote-expr \"v:lua.UnrealOpen('%s', %d, %d)\""),
		GNeovimPipe, *Quoted, Line, Column);

	// detached and really hidden: no console flashes, and the editor doesn't wait on Neovim
	FProcHandle Proc = FPlatformProcess::CreateProc(*NvimPath, *Args, true, true, true, nullptr, 0, nullptr, nullptr);
	if (!Proc.IsValid())
	{
		UE_LOG(LogNeovimSourceCodeAccess, Warning, TEXT("Failed to run %s %s"), *NvimPath, *Args);
		return false;
	}
	FPlatformProcess::CloseProc(Proc);
	return true;
}

bool FNeovimSourceCodeAccessor::LaunchNeovim(const FString& Path, int32 Line, int32 Column)
{
	const FString Root = ProjectRoot();
	const FString Cursor = Line > 0 ? FString::Printf(TEXT("\"+call cursor(%d, %d)\" "), Line, FMath::Max(Column, 1)) : FString();
	const FString NvimArgs = FString::Printf(TEXT("%s\"%s\""), *Cursor, *Path);

	FProcHandle Proc;
	if (!TerminalPath.IsEmpty())
	{
		// Neovim starts in the project, so the VimEnter hook in unreal.lua claims the pipe for later requests
		const FString Args = FString::Printf(TEXT("-d \"%s\" \"%s\" %s"), *Root, *NvimPath, *NvimArgs);
		Proc = FPlatformProcess::CreateProc(*TerminalPath, *Args, true, false, false, nullptr, 0, *Root, nullptr);
	}
	else
	{
		// not detached: the editor has no console, so Windows gives nvim a new one
		Proc = FPlatformProcess::CreateProc(*NvimPath, *NvimArgs, false, false, false, nullptr, 0, *Root, nullptr);
	}

	if (!Proc.IsValid())
	{
		UE_LOG(LogNeovimSourceCodeAccess, Warning, TEXT("Failed to start Neovim for %s"), *Path);
		return false;
	}
	FPlatformProcess::CloseProc(Proc);
	return true;
}

#undef LOCTEXT_NAMESPACE
