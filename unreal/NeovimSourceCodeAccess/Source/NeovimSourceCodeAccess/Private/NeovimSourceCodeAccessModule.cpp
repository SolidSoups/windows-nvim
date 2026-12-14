#include "Features/IModularFeatures.h"
#include "Modules/ModuleInterface.h"
#include "Modules/ModuleManager.h"
#include "NeovimSourceCodeAccessor.h"

// The Source Code Editor dropdown lists every feature registered under "SourceCodeAccessor"
class FNeovimSourceCodeAccessModule : public IModuleInterface
{
public:
	virtual void StartupModule() override
	{
		Accessor.RefreshAvailability();
		IModularFeatures::Get().RegisterModularFeature(TEXT("SourceCodeAccessor"), &Accessor);
	}

	virtual void ShutdownModule() override
	{
		IModularFeatures::Get().UnregisterModularFeature(TEXT("SourceCodeAccessor"), &Accessor);
	}

private:
	FNeovimSourceCodeAccessor Accessor;
};

IMPLEMENT_MODULE(FNeovimSourceCodeAccessModule, NeovimSourceCodeAccess)
