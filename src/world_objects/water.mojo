# world_objects/water.mojo -- translated from world_objects/water.py

from meshes.quad_mesh import QuadMesh

struct Water(ImplicitlyCopyable):
    var mesh: QuadMesh

    def __init__(out self) raises:
        self.mesh = QuadMesh()

    def build(mut self) raises:
        self.mesh.create()

    def render(self) raises:
        self.mesh.render()
