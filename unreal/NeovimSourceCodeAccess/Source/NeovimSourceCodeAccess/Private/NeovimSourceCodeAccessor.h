#pragma once

#include "ISourceCodeAccessor.h"

// Forwards the editor's "open this file" requests to a Neovim listening on \\.\pipe\nvim-unreal
// (started by lua/config/unreal.lua), or starts one in Windows Terminal when none is running.
class FNeovimSourceCodeAccessor : public ISourceCodeAccessor
{
public:
	/** ISourceCodeAccessor implementation */
	virtual void RefreshAvailability() final;
	virtual bool CanAccessSourceCode() const final;
	virtual FName GetFName() const final;
	virtual FText GetNameText() const final;
	virtual FText GetDescriptionText() const final;
	virtual bool OpenSolution() final;
	virtual bool OpenSolutionAtPath(const FString& InSolutionPath) final;
	virtual bool DoesSolutionExist() const final;
	virtual bool OpenFileAtLine(const FString& FullPath, int32 LineNumber, int32 ColumnNumber = 0) final;
	virtual bool OpenSourceFiles(const TArray<FString>& AbsoluteSourcePaths) final;
	virtual bool AddSourceFiles(const TArray<FString>& AbsoluteSourcePaths, const TArray<FString>& AvailableModules) final;
	virtual bool SaveAllOpenDocuments() const final;
	virtual void Tick(const float DeltaTime) final;

private:
	bool Open(const FString& Path, int32 Line, int32 Column);
	bool SendToRunningNeovim(const FString& Path, int32 Line, int32 Column);
	bool LaunchNeovim(const FString& Path, int32 Line, int32 Column);

	FString NvimPath;
	FString TerminalPath;
};
