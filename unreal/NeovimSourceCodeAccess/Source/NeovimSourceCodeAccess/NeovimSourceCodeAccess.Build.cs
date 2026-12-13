using UnrealBuildTool;

public class NeovimSourceCodeAccess : ModuleRules
{
	public NeovimSourceCodeAccess(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;

		PrivateDependencyModuleNames.AddRange(new string[]
		{
			"Core",
			"SourceCodeAccess",
		});
	}
}
