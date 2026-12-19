cuda_tile.module @m {
  entry @layernorm_bf16_tail(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xbf16>, token
    %10 = ftof %8 rounding<nearest_even> : tile<1x512xbf16> -> tile<1x512xf32>
    %11 = reshape %10 : tile<1x512xf32> -> tile<512xf32>
    %12 = reduce %11 dim=0 identities=[0.0 : f32] : tile<512xf32> -> tile<f32> (%13: tile<f32>, %14: tile<f32>) {
      %15 = addf %13, %14 rounding<nearest_even> : tile<f32>
      yield %15 : tile<f32>
    }
    %16 = constant <f32: 257.0> : tile<f32>
    %17 = divf %12, %16 rounding<nearest_even> : tile<f32>
    %18 = reshape %17 : tile<f32> -> tile<1x1xf32>
    %19 = broadcast %18 : tile<1x1xf32> -> tile<1x512xf32>
    %20 = subf %10, %19 rounding<nearest_even> : tile<1x512xf32>
    %21 = constant <i32: 512> : tile<i32>
    %22 = muli %1, %21 : tile<i32>
    %23 = reshape %22 : tile<i32> -> tile<1x1xi32>
    %24 = broadcast %23 : tile<1x1xi32> -> tile<1x512xi32>
    %25 = iota : tile<1xi32>
    %26 = reshape %25 : tile<1xi32> -> tile<1x1xi32>
    %27 = broadcast %26 : tile<1x1xi32> -> tile<1x512xi32>
    %28 = constant <i32: 0> : tile<1x512xi32>
    %29 = muli %27, %28 : tile<1x512xi32>
    %30 = addi %24, %29 : tile<1x512xi32>
    %31 = iota : tile<512xi32>
    %32 = reshape %31 : tile<512xi32> -> tile<1x512xi32>
    %33 = addi %30, %32 : tile<1x512xi32>
    %34 = constant <i32: 257> : tile<1x512xi32>
    %35 = cmpi less_than %33, %34, signed : tile<1x512xi32> -> tile<1x512xi1>
    %36 = constant <f32: 0.0> : tile<1x512xf32>
    %37 = select %35, %20, %36 : tile<1x512xi1>, tile<1x512xf32>
    %38 = mulf %37, %37 rounding<nearest_even> : tile<1x512xf32>
    %39 = reshape %38 : tile<1x512xf32> -> tile<512xf32>
    %40 = reduce %39 dim=0 identities=[0.0 : f32] : tile<512xf32> -> tile<f32> (%41: tile<f32>, %42: tile<f32>) {
      %43 = addf %41, %42 rounding<nearest_even> : tile<f32>
      yield %43 : tile<f32>
    }
    %44 = divf %40, %16 rounding<nearest_even> : tile<f32>
    %45 = addf %44, %arg3 rounding<nearest_even> : tile<f32>
    %46 = sqrt %45 rounding<nearest_even> : tile<f32>
    %47 = constant <i32: 0> : tile<i32>
    %48 = subf %10, %19 rounding<nearest_even> : tile<1x512xf32>
    %49 = reshape %46 : tile<f32> -> tile<1x1xf32>
    %50 = broadcast %49 : tile<1x1xf32> -> tile<1x512xf32>
    %51 = divf %48, %50 rounding<nearest_even> : tile<1x512xf32>
    %52 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %53 = make_tensor_view %52, shape = [1, 257], strides = [257, 1] : tensor_view<1x257xf32, strides=[257, 1]>
    %54 = make_partition_view %53 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %55, %56 = load_view_tko weak %54[%47, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xf32>, token
    %57 = mulf %51, %55 rounding<nearest_even> : tile<1x512xf32>
    %58 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %59 = make_tensor_view %58, shape = [1, 257], strides = [257, 1] : tensor_view<1x257xf32, strides=[257, 1]>
    %60 = make_partition_view %59 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %61, %62 = load_view_tko weak %60[%47, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xf32>, token
    %63 = addf %57, %61 rounding<nearest_even> : tile<1x512xf32>
    %64 = ftof %63 rounding<nearest_even> : tile<1x512xf32> -> tile<1x512xbf16>
    %65 = assume div_by<16>, %arg4 : tile<ptr<bf16>>
    %66 = make_tensor_view %65, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %67 = make_partition_view %66 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %68, %69, %70 = get_tile_block_id : tile<i32>
    %71 = store_view_tko weak %64, %67[%5, %69] token=%0 : tile<1x512xbf16>, partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
