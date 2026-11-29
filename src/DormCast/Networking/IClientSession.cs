using DormCast.Audio;

namespace DormCast.Networking;

internal interface IClientSession
{
    string Id { get; }
    bool Connected { get; }
    object Snapshot();
    void PushHostState();
    void Enqueue(EncodedFrame frame);
    Task EndAsync();
}
