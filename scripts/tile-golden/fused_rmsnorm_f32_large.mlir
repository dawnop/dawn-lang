cuda_tile.module @m {
  entry @fused_rmsnorm_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 4> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = for %6 in (%1 to %2, step %3) : tile<i32> iter_values(%7 = %4) -> (tile<f32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %9 = make_tensor_view %8, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<f32>>
      %17 = make_tensor_view %16, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
      %19, %20 = load_view_tko weak %18[%11, %6] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %21 = addf %14, %19 rounding<nearest_even> : tile<1x1024xf32>
      %22 = mulf %21, %21 rounding<nearest_even> : tile<1x1024xf32>
      %23 = reshape %22 : tile<1x1024xf32> -> tile<1024xf32>
      %24 = reduce %23 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%25: tile<f32>, %26: tile<f32>) {
        %27 = addf %25, %26 rounding<nearest_even> : tile<f32>
        yield %27 : tile<f32>
      }
      %28 = addf %7, %24 rounding<nearest_even> : tile<f32>
      continue %28 : tile<f32>
    }
    %29 = constant <f32: 4096.0> : tile<f32>
    %30 = divf %5, %29 rounding<nearest_even> : tile<f32>
    %31 = addf %30, %arg3 rounding<nearest_even> : tile<f32>
    %32 = sqrt %31 rounding<nearest_even> : tile<f32>
    %33 = constant <i32: 0> : tile<i32>
    %34 = constant <i32: 0> : tile<i32>
    %35 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %36 = make_tensor_view %35, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
    %37 = make_partition_view %36 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %38, %39, %40 = get_tile_block_id : tile<i32>
    %41, %42 = load_view_tko weak %37[%38, %34] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %43 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %44 = make_tensor_view %43, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
    %45 = make_partition_view %44 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %46, %47 = load_view_tko weak %45[%38, %34] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %48 = addf %41, %46 rounding<nearest_even> : tile<1x1024xf32>
    %49 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %50 = make_tensor_view %49, shape = [1, 4096], strides = [4096, 1] : tensor_view<1x4096xf32, strides=[4096, 1]>
    %51 = make_partition_view %50 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %52, %53 = load_view_tko weak %51[%33, %34] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %54 = reshape %32 : tile<f32> -> tile<1x1xf32>
    %55 = broadcast %54 : tile<1x1xf32> -> tile<1x1024xf32>
    %56 = divf %48, %55 rounding<nearest_even> : tile<1x1024xf32>
    %57 = mulf %56, %52 rounding<nearest_even> : tile<1x1024xf32>
    %58 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %59 = make_tensor_view %58, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
    %60 = make_partition_view %59 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %61, %62, %63 = get_tile_block_id : tile<i32>
    %64 = constant <i32: 4> : tile<i32>
    %65 = muli %62, %64 : tile<i32>
    %66 = store_view_tko weak %57, %60[%38, %65] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %67 = constant <i32: 1> : tile<i32>
    %68, %69 = load_view_tko weak %37[%38, %67] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %70, %71 = load_view_tko weak %45[%38, %67] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %72 = addf %68, %70 rounding<nearest_even> : tile<1x1024xf32>
    %73, %74 = load_view_tko weak %51[%33, %67] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %75 = divf %72, %55 rounding<nearest_even> : tile<1x1024xf32>
    %76 = mulf %75, %73 rounding<nearest_even> : tile<1x1024xf32>
    %77 = constant <i32: 4> : tile<i32>
    %78 = muli %62, %77 : tile<i32>
    %79 = constant <i32: 1> : tile<i32>
    %80 = addi %78, %79 : tile<i32>
    %81 = store_view_tko weak %76, %60[%38, %80] token=%66 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %82 = constant <i32: 2> : tile<i32>
    %83, %84 = load_view_tko weak %37[%38, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %85, %86 = load_view_tko weak %45[%38, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %87 = addf %83, %85 rounding<nearest_even> : tile<1x1024xf32>
    %88, %89 = load_view_tko weak %51[%33, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %90 = divf %87, %55 rounding<nearest_even> : tile<1x1024xf32>
    %91 = mulf %90, %88 rounding<nearest_even> : tile<1x1024xf32>
    %92 = constant <i32: 4> : tile<i32>
    %93 = muli %62, %92 : tile<i32>
    %94 = constant <i32: 2> : tile<i32>
    %95 = addi %93, %94 : tile<i32>
    %96 = store_view_tko weak %91, %60[%38, %95] token=%81 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %97 = constant <i32: 3> : tile<i32>
    %98, %99 = load_view_tko weak %37[%38, %97] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %100, %101 = load_view_tko weak %45[%38, %97] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %102 = addf %98, %100 rounding<nearest_even> : tile<1x1024xf32>
    %103, %104 = load_view_tko weak %51[%33, %97] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %105 = divf %102, %55 rounding<nearest_even> : tile<1x1024xf32>
    %106 = mulf %105, %103 rounding<nearest_even> : tile<1x1024xf32>
    %107 = constant <i32: 4> : tile<i32>
    %108 = muli %62, %107 : tile<i32>
    %109 = constant <i32: 3> : tile<i32>
    %110 = addi %108, %109 : tile<i32>
    %111 = store_view_tko weak %106, %60[%38, %110] token=%96 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
